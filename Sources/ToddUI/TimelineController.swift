import Foundation
import Observation
import ToddCore

enum TimelineFilter: Hashable {
    case all, favorites
    case plugin(String)
}

/// タイムラインの表示と、プラグインの定期実行。
@MainActor
@Observable
final class TimelineController {
    private(set) var entries: [TimelineEntry] = []
    private(set) var statuses: [String: PluginStatus] = [:]
    /// 取得中のプラグイン
    private(set) var fetching: Set<String> = []
    /// オーナーが閉じたエラー。同じ失敗が自動の取得で繰り返されても、また出さない。
    private var dismissed: [String: String] = [:]
    private var configurations: [String: PluginConfiguration] = [:]
    private var approved: [String: [String: String]] = [:]
    var filter = TimelineFilter.all

    let catalog: PluginCatalog
    let store: TimelineStore
    private let approvals: PluginApprovals
    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }
    @ObservationIgnored private let loadEnvironment: @Sendable () async -> [String: String]
    @ObservationIgnored private var environment: [String: String]?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var reloading: Task<Void, Never>?
    @ObservationIgnored private var needsReload = false

    init(
        paths: ToddPaths, catalog: PluginCatalog? = nil,
        loadEnvironment: @escaping @Sendable () async -> [String: String] = { await AgentEnvironment.shared.value }
    ) throws {
        store = try TimelineStore(paths: paths)
        approvals = PluginApprovals(paths: paths)
        self.catalog = catalog ?? PluginCatalog(paths: paths)
        self.loadEnvironment = loadEnvironment
    }

    var visible: [TimelineEntry] {
        switch filter {
        case .all: entries
        case .favorites: entries.filter(\.isFavorite)
        case .plugin(let id): entries.filter { $0.plugin == id }
        }
    }

    var enabledPlugins: [Plugin] { catalog.plugins.filter { state($0) == .enabled } }
    var disabledPlugins: [Plugin] { catalog.plugins.filter { state($0) == .disabled } }
    /// 有効にしたあとで設定が変わり、確認を待っているプラグイン
    var changedPlugins: [Plugin] { catalog.plugins.filter { state($0) == .changed } }

    private func state(_ plugin: Plugin) -> PluginApprovals.State {
        PluginApprovals.state(plugin.id, approved, configurations)
    }

    func configuration(of plugin: Plugin) -> PluginConfiguration {
        configurations[plugin.id] ?? PluginConfiguration()
    }

    /// 確認のために見せる設定。読み取れない値があれば、書かれているまま見せる。
    static func describe(_ configuration: PluginConfiguration, for plugin: Plugin) -> String {
        let values = (try? plugin.settings(configuration).mapValues(\.text)) ?? configuration.settings
        return values.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }

    func start() async {
        do {
            try await perform { try $0.removeExpired() }
        } catch {
            reportError(error)
        }
        await reload()
        environment = await loadEnvironment()
        fetchDue()
        // 取得するかどうかは、プラグインごとの間隔に従ってTimelineStoreが決める。
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fetchDue() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        environment = nil
    }

    /// 共有の設定の変更を反映する。
    func configure(_ plugins: [String: PluginConfiguration]) {
        guard plugins != configurations else { return }
        configurations = plugins
        pluginsChanged()
    }

    /// 有効にするか、変わった設定を認める。
    /// 見せたあとで設定が変わっても、見せていない設定を認めないように、見せた設定を受け取る。
    func approve(_ plugin: Plugin, _ configuration: PluginConfiguration) {
        change { try $0.approve(plugin.id, configuration) }
    }

    func disable(_ plugin: Plugin) { change { try $0.revoke(plugin.id) } }

    private func change(_ work: (PluginApprovals) throws -> Void) {
        do {
            try work(approvals)
            try readApprovals()
        } catch {
            reportError(error)
        }
    }

    private func readApprovals() throws {
        let next = try approvals.read()
        guard next != approved else { return }
        approved = next
        pluginsChanged()
    }

    /// 新しく有効になったプラグインは、すぐに取得する。
    private func pluginsChanged() {
        if case .plugin(let id) = filter, !enabledPlugins.contains(where: { $0.id == id }) { filter = .all }
        fetchDue()
    }

    // MARK: 取得

    func fetchNow() {
        dismissed = [:]
        fetch(force: true)
    }

    /// 一覧の上に出すエラー
    func error(of plugin: Plugin) -> String? {
        statuses[plugin.id]?.error.flatMap { $0 == dismissed[plugin.id] ? nil : $0 }
    }

    func dismissError(of plugin: Plugin) { dismissed[plugin.id] = statuses[plugin.id]?.error }

    private func fetchDue() { fetch(force: false) }

    private func fetch(force: Bool) {
        guard let environment else { return }
        for plugin in enabledPlugins where !fetching.contains(plugin.id) {
            // 時刻が来ていないのに「取得中」と表示しないように、先に確かめる。
            guard force || statuses[plugin.id]?.isDue(plugin) != false else { continue }
            fetching.insert(plugin.id)
            let configuration = configurations[plugin.id]
            Task {
                // 失敗の理由は記録され、一覧の上に表示される。定期実行のたびに警告は出さない。
                _ = try? await perform { try $0.fetch(plugin, configuration, environment: environment, force: force) }
                fetching.remove(plugin.id)
                await reload()
            }
        }
    }

    // MARK: 読み込み

    /// 重なった要求はまとめ、最後の要求より後の記録を必ず読む。
    func reload() async {
        needsReload = true
        if let reloading { return await reloading.value }
        let ids = catalog.plugins.map(\.id)
        let task = Task { @MainActor in
            while needsReload {
                needsReload = false
                do {
                    try readApprovals()
                    let (entries, statuses) = try await perform { store in
                        (try store.entries(), try Dictionary(uniqueKeysWithValues: ids.map { ($0, try store.status($0)) }))
                    }
                    if entries != self.entries { self.entries = entries }
                    if statuses != self.statuses { self.statuses = statuses }
                    // 一度直ったあとの失敗は、同じ内容でも知らせる。
                    let remaining = dismissed.filter { statuses[$0.key]?.error != nil }
                    if remaining != dismissed { dismissed = remaining }
                } catch {
                    reportError(error)
                }
            }
            reloading = nil
        }
        reloading = task
        await task.value
    }

    func entry(_ id: String) -> TimelineEntry? { entries.first { $0.id == id } }

    func toggleFavorite(_ entry: TimelineEntry) {
        Task {
            do {
                try await perform { try $0.setFavorite(entry.id, !entry.isFavorite) }
            } catch {
                reportError(error)
            }
            await reload()
        }
    }

    /// プラグインの実行は長くかかるので、Swiftの並行処理のスレッドを塞がないように別のスレッドで動かす。
    private func perform<Value: Sendable>(_ work: @escaping @Sendable (TimelineStore) throws -> Value) async throws -> Value {
        let store = store
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work(store) })
            }
        }
    }
}
