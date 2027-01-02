import Foundation
import Observation
import ToddCore

/// プラグインの拡張(ボタン、欄、ツリーの表示、通知)を画面につなぐ。
@MainActor
@Observable
final class PluginController {
    /// 有効なプラグイン
    private(set) var enabled: [Plugin] = []
    /// 選択中のタスクと、そのfrontmatter
    private(set) var selected: (task: String, data: [String: JSONValue])?
    private(set) var views: [PluginRecords.View] = []
    /// ツリーの行に出す文字
    private(set) var badges: [String: String] = [:]
    /// ボタンを押して開いているダイアログ
    var request: PluginActionRequest?

    @ObservationIgnored private let tasks: TaskStore
    @ObservationIgnored private let timeline: TimelineController
    @ObservationIgnored private let loadEnvironment: @Sendable () async -> [String: String]
    /// 開いたときの表示を取得し終えた、`plugin task` の組
    @ObservationIgnored private var opened: Set<String> = []
    @ObservationIgnored private var isDelivering = false
    @ObservationIgnored private var needsDelivery = false
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }

    init(
        tasks: TaskStore, timeline: TimelineController,
        loadEnvironment: @escaping @Sendable () async -> [String: String] = { await AgentEnvironment.shared.value }
    ) {
        (self.tasks, self.timeline, self.loadEnvironment) = (tasks, timeline, loadEnvironment)
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        deliver()
        guard !isRefreshing, enabled.contains(where: { $0.manifest.view?.refreshes.contains(.interval) == true }) else { return }
        isRefreshing = true
        Task {
            await perform { try $0.refreshDueViews() }
            isRefreshing = false
        }
    }

    /// タスクや設定、選択が変わったときに呼ぶ。
    func update(configuration: [String: PluginConfiguration], selection: String?) {
        let enabled = PluginHost.enabled(timeline.catalog, configuration)
        let isNew = enabled != self.enabled
        if isNew { self.enabled = enabled }
        select(selection)
        reload()
        if isNew { tick() } else { deliver() }
    }

    /// 選んだタスクの専用キーを読み、開いたときに取得する表示を取り直す。
    func select(_ task: String?) {
        if task != selected?.task { opened = [] }
        guard let task, !enabled.isEmpty else {
            if selected != nil { selected = nil }
            return
        }
        let data = (try? tasks.data(of: task)) ?? [:]
        let keys = Set(data.keys)
        if selected?.task != task || selected?.data != data { selected = (task, data) }
        for plugin in enabled where PluginHost.shows(plugin, keys: keys, on: .open) && opened.insert("\(plugin.id) \(task)").inserted {
            refreshView(plugin, task: task)
        }
    }

    func refreshView(_ plugin: Plugin, task: String) {
        Task { await perform { try $0.refreshView(plugin, tasks: [task]) } }
    }

    /// 取得済みの表示を読み直す。CLIで取り直したときにも呼ばれる。
    func reload() {
        let ids = Set(enabled.filter { $0.manifest.view != nil }.map(\.id))
        let views = ids.isEmpty ? [] : ((try? PluginRecords(paths: tasks.paths).views()) ?? []).filter { ids.contains($0.plugin) }
        if views != self.views { self.views = views }
        let badges = Dictionary(grouping: views.filter { $0.display.badge != nil }, by: \.task)
            .mapValues { $0.compactMap(\.display.badge).joined(separator: " ") }
        if badges != self.badges { self.badges = badges }
    }

    private func deliver() {
        needsDelivery = true
        guard !isDelivering else { return }
        isDelivering = true
        Task {
            while needsDelivery {
                needsDelivery = false
                if PluginRecords.hasPendingEvents(tasks.paths) { await perform { try $0.deliverEvents() } }
            }
            isDelivering = false
        }
    }

    // MARK: 出すもの

    func actions(_ target: PluginManifest.Action.Target, task: String? = nil) -> [(plugin: Plugin, action: PluginManifest.Action)] {
        // 専用キーを読む前のタスクには、出さない。
        guard target == .daily || task != nil && selected?.task == task else { return [] }
        return PluginHost.actions(target, data: target == .daily ? [:] : selected!.data, in: enabled)
    }

    func views(of task: String) -> [(plugin: Plugin, view: PluginRecords.View)] {
        enabled.compactMap { plugin in
            views.first { $0.plugin == plugin.id && $0.task == task }.map { (plugin, $0) }
        }
    }

    func completions(_ tasks: [String]) -> [(plugin: Plugin, completion: PluginManifest.Completion)] {
        guard !enabled.isEmpty else { return [] }
        return PluginHost.completions(keys: tasks.map { (try? self.tasks.dataKeys(of: $0)) ?? [] }, in: enabled)
    }

    // MARK: 実行

    /// プラグインは長くかかるので、別のスレッドで動かす。
    func run<Value: Sendable>(_ work: @escaping @Sendable (PluginHost) throws -> Value) async throws -> Value {
        let environment = await loadEnvironment(), tasks = tasks, catalog = timeline.catalog
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work(PluginHost(tasks: tasks, catalog: catalog, environment: environment)) })
            }
        }
    }

    private func perform(_ work: @escaping @Sendable (PluginHost) throws -> Void) async {
        do {
            try await run(work)
        } catch {
            reportError(error)
        }
        reload()
    }
}
