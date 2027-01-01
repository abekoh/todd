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
    /// オーナーが始めた更新が続いているタブ。自動の取得は含まない。
    private var refreshing: Set<TimelineFilter> = []
    /// オーナーが閉じたエラー。同じ失敗が自動の取得で繰り返されても、また出さない。
    private var dismissed: [String: String] = [:]
    private var configurations: [String: PluginConfiguration] = [:]
    @ObservationIgnored private var snapshot: TaskSnapshot?
    private(set) var showToddEvents = true
    var filter = TimelineFilter.all
    private var tabOrder: [String] = []

    private(set) var catalog: PluginCatalog
    @ObservationIgnored private let loadCatalog: @Sendable () -> PluginCatalog
    @ObservationIgnored private var reloadingCatalog: Task<Void, Never>?
    @ObservationIgnored private var needsCatalog = false
    let store: TimelineStore
    /// 取得を終えたあとに、出来事をタスクに書くために呼ぶ。
    @ObservationIgnored var didFetch: () async -> Void = {}
    /// タスクのLogsを読み直すために呼ぶ。
    @ObservationIgnored var reloadTasks: () async -> Void = {}
    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }
    @ObservationIgnored private let loadEnvironment: @Sendable () async -> [String: String]
    @ObservationIgnored private var environment: [String: String]?
    @ObservationIgnored private var fetches: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var reloading: Task<Void, Never>?
    @ObservationIgnored private var needsReload = false

    init(
        paths: ToddPaths, catalog: PluginCatalog? = nil,
        loadEnvironment: @escaping @Sendable () async -> [String: String] = { await AgentEnvironment.shared.value }
    ) throws {
        store = try TimelineStore(paths: paths)
        loadCatalog = { catalog ?? PluginCatalog(paths: paths) }
        self.catalog = loadCatalog()
        self.loadEnvironment = loadEnvironment
    }

    var visible: [TimelineEntry] {
        switch filter {
        case .all: entries
        case .favorites: entries.filter(\.isFavorite)
        case .plugin(let id): entries.filter { $0.plugin == id }
        }
    }

    var enabledPlugins: [Plugin] { catalog.timeline.filter { configuration(of: $0).enabled == true } }
    var disabledPlugins: [Plugin] { catalog.timeline.filter { configuration(of: $0).enabled != true } }

    /// 並べ替えられるタブのID。既定の順。
    var defaultTabs: [String] { (showToddEvents ? ["todd"] : []) + enabledPlugins.map(\.id) }
    /// 並べ替えられるタブのIDを、表示する順に並べたもの。
    var tabs: [String] { Configuration.ordered(defaultTabs, by: tabOrder) }

    func configuration(of plugin: Plugin) -> PluginConfiguration {
        configurations[plugin.id] ?? PluginConfiguration()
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

    func updateTasks(_ snapshot: TaskSnapshot, service: TaskService) async {
        self.snapshot = snapshot
        showToddEvents = snapshot.configuration.showToddEvents
        if tabOrder != snapshot.configuration.timelineTabs { tabOrder = snapshot.configuration.timelineTabs }
        if !showToddEvents, filter == .plugin("todd") { filter = .all }
        configure(snapshot.configuration.plugins)
        let sources = Set(catalog.timeline.map(\.name))
        do {
            _ = try await service.perform { [store] in try store.importLogs(from: $0, snapshot: snapshot, excluding: sources) }
        } catch {
            reportError(error)
        }
        await reload()
    }

    /// 共有の設定の変更を反映する。新しく有効になったプラグインは、すぐに取得する。
    func configure(_ plugins: [String: PluginConfiguration]) {
        guard plugins != configurations else { return }
        configurations = plugins
        leaveMissingTab()
        fetchDue()
    }

    /// 取り込みや削除のあとに、プラグインの一覧を読み直す。CLIで変えたときにも呼ばれる。
    /// 重なった要求はまとめ、最後の要求より後の内容を必ず読む。
    func reloadCatalog() async {
        needsCatalog = true
        if let reloadingCatalog { return await reloadingCatalog.value }
        let load = loadCatalog
        let task = Task { @MainActor in
            while needsCatalog {
                needsCatalog = false
                await update(await Task.detached(priority: .userInitiated) { load() }.value)
            }
            reloadingCatalog = nil
        }
        reloadingCatalog = task
        await task.value
    }

    private func update(_ catalog: PluginCatalog) async {
        guard catalog != self.catalog else { return }
        PluginIcon.forget()
        self.catalog = catalog
        leaveMissingTab()
        await reload()
        fetchDue()
    }

    /// 無効にしたか、削除したプラグインのタブを開いていれば、Allに戻す。
    private func leaveMissingTab() {
        if case .plugin(let id) = filter, id != "todd", !enabledPlugins.contains(where: { $0.id == id }) { filter = .all }
    }

    // MARK: 取得

    /// 表示中のタブを、オーナーが更新している間か
    var isRefreshing: Bool { refreshing.contains(filter) }

    /// 表示中のタブに、更新する対象があるか
    var canRefresh: Bool { filter == .plugin("todd") || !refreshTargets.isEmpty }

    private var refreshTargets: [Plugin] {
        guard case .plugin(let id) = filter else { return enabledPlugins }
        return enabledPlugins.filter { $0.id == id }
    }

    /// 表示中のタブの分だけを更新する。自動で取得中のプラグインは、その取得が終わるのを待つ。
    func refresh() {
        guard canRefresh, !isRefreshing else { return }
        let filter = filter, targets = refreshTargets
        refreshing.insert(filter)
        for plugin in targets { dismissed[plugin.id] = nil }
        Task {
            // すぐに終わっても、更新したことが分かるだけの間は表示する。
            async let shown: Void? = try? Task.sleep(for: .milliseconds(500))
            if filter == .plugin("todd") {
                await reloadTasks()
            } else {
                if environment == nil { environment = await loadEnvironment() }
                fetch(targets, force: true)
                for plugin in targets { await fetches[plugin.id]?.value }
            }
            _ = await shown
            refreshing.remove(filter)
        }
    }

    /// 一覧の上に出すエラー
    func error(of plugin: Plugin) -> String? {
        statuses[plugin.id]?.error.flatMap { $0 == dismissed[plugin.id] ? nil : $0 }
    }

    func dismissError(of plugin: Plugin) { dismissed[plugin.id] = statuses[plugin.id]?.error }

    private func fetchDue() { fetch(enabledPlugins, force: false) }

    private func fetch(_ plugins: [Plugin], force: Bool) {
        guard let environment else { return }
        for plugin in plugins where !fetching.contains(plugin.id) {
            // 時刻が来ていないのに「取得中」と表示しないように、先に確かめる。
            guard force || statuses[plugin.id]?.isDue(plugin) != false else { continue }
            fetching.insert(plugin.id)
            let configuration = configurations[plugin.id]
            fetches[plugin.id] = Task {
                // 失敗の理由は記録され、一覧の上に表示される。定期実行のたびに警告は出さない。
                if (try? await perform { try $0.fetch(plugin, configuration, environment: environment, force: force) }) == true { await didFetch() }
                fetching.remove(plugin.id)
                fetches[plugin.id] = nil
                await reload()
            }
        }
    }

    // MARK: 読み込み

    /// 重なった要求はまとめ、最後の要求より後の記録を必ず読む。
    func reload() async {
        needsReload = true
        if let reloading { return await reloading.value }
        let task = Task { @MainActor in
            while needsReload {
                needsReload = false
                do {
                    let snapshot = self.snapshot, ids = catalog.timeline.map(\.id)
                    let (entries, statuses) = try await perform { store in
                        (try store.entries(snapshot: snapshot), try Dictionary(uniqueKeysWithValues: ids.map { ($0, try store.status($0)) }))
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

    /// AIに項目を伝える文字列。件名は第三者が書いた文なので、取得元とIDだけにする。
    func reference(to entry: TimelineEntry) -> String {
        "\(entry.plugin == "todd" ? "TODD" : catalog[entry.plugin]?.name ?? entry.plugin)のタイムライン項目 \(entry.id)"
    }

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
