import Foundation

/// 有効なプラグインの拡張を動かす。GUIとCLIの両方が使う。
public struct PluginHost: Sendable {
    public let tasks: TaskStore
    public let catalog: PluginCatalog
    private let environment: [String: String]
    private let now: @Sendable () -> Date

    public init(tasks: TaskStore, catalog: PluginCatalog? = nil, environment: [String: String], now: @escaping @Sendable () -> Date = { Date() }) {
        (self.tasks, self.environment, self.now) = (tasks, environment, now)
        self.catalog = catalog ?? PluginCatalog(paths: tasks.paths)
    }

    /// 有効なタイムラインのプラグイン。操作や欄を出すのは、これだけにする。
    public static func enabled(_ catalog: PluginCatalog, _ configuration: [String: PluginConfiguration]) -> [Plugin] {
        catalog.timeline.filter { configuration[$0.id]?.enabled == true }
    }

    private func configurations() throws -> [String: PluginConfiguration] { try tasks.configuration().plugins }

    private func settings(_ plugin: Plugin) throws -> [String: PluginValue] {
        let configuration = try configurations()[plugin.id]
        guard configuration?.enabled == true else {
            throw ToddError(.failed, "\(plugin.name)は無効です。todd plugin enable \(plugin.id) で有効にしてください")
        }
        return try plugin.settings(configuration)
    }

    // MARK: 出す操作

    private static func matches(_ keys: Set<String>, when: String?, unless: String? = nil) -> Bool {
        when.map(keys.contains) != false && unless.map(keys.contains) != true
    }

    /// `data` は、対象のタスクのfrontmatter。Daily Noteでは空にする。
    public static func actions(
        _ target: PluginManifest.Action.Target, data: [String: JSONValue], in plugins: [Plugin]
    ) -> [(plugin: Plugin, action: PluginManifest.Action)] {
        let keys = Set(data.keys)
        return plugins.flatMap { plugin in
            (plugin.manifest.actions ?? []).filter {
                // URLを開くボタンは、開けるURLがあるときだけ出す。
                $0.target == target && matches(keys, when: $0.when, unless: $0.unless) && (!$0.opensURL || $0.url(in: data) != nil)
            }.map { (plugin, $0) }
        }
    }

    /// 完了の画面に出すチェックボックス。サブタスクも完了にするので、どれかが条件に合えば出す。
    public static func completions(
        keys: [Set<String>], in plugins: [Plugin]
    ) -> [(plugin: Plugin, completion: PluginManifest.Completion)] {
        plugins.compactMap { plugin in
            guard let completion = plugin.manifest.completion, keys.contains(where: { matches($0, when: completion.when) }) else { return nil }
            return (plugin, completion)
        }
    }

    public static func shows(_ plugin: Plugin, keys: Set<String>, on refresh: PluginManifest.Display.Refresh) -> Bool {
        guard let view = plugin.manifest.view, view.refreshes.contains(refresh) else { return false }
        return matches(keys, when: view.when)
    }

    // MARK: ボタン

    /// Noteは、題で選ぶ。`nil` は先頭のNote。
    public func context(task id: String, note title: String?) throws -> PluginContext {
        var context = PluginContext(task: try tasks.pluginTask(id))
        guard let title else { return context }
        let notes = try tasks.body(of: id).notes
        guard let note = notes.first(where: { $0.title == title }) else { throw ToddError(.notFound, "Noteが見つかりません: \(title)") }
        context.note = .init(title: title, text: note.text)
        return context
    }

    public func choices(_ plugin: Plugin, _ action: PluginManifest.Action, _ context: PluginContext) throws -> [String: [PluginChoice]] {
        try PluginRunner.choices(plugin, action: action, context: context, settings: try settings(plugin), environment: environment)
    }

    /// 入力の文字列を、宣言した型に合わせる。省いたものは既定の値にする。
    static func inputs(_ action: PluginManifest.Action, _ values: [String: String], choices: [String: [PluginChoice]]) throws -> [String: PluginValue] {
        let declared = action.inputs ?? []
        if let unknown = values.keys.sorted().first(where: { key in !declared.contains { $0.key == key } }) {
            throw ToddError(.invalidInput, "入力にない項目です: \(Plugin.visible(unknown))")
        }
        var result: [String: PluginValue] = [:]
        for input in declared {
            let text = values[input.key] ?? input.defaultText
            if input.required == true, text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                throw ToddError(.invalidInput, "\(input.key)(\(input.label))は必ず指定してください")
            }
            guard let text else { continue }
            result[input.key] = try input.parse(text, fetched: choices[input.key]?.map(\.value))
        }
        return result
    }

    /// ボタンの操作。タスクやNoteのボタンなら、返された内容をタスクに書く。Daily Noteのボタンは、何も書かない。
    public func run(
        _ plugin: Plugin, _ action: PluginManifest.Action, _ context: PluginContext, inputs values: [String: String]
    ) throws -> PluginOutcome {
        let settings = try settings(plugin)
        if action.opensURL {
            guard let url = action.url(in: context.task?.data ?? [:]) else { throw ToddError(.failed, "開けるURLがありません") }
            return PluginOutcome(url: url.absoluteString)
        }
        // 動的な選択肢は、指定した値を確かめるために、あらためて取得する。
        let needsChoices = action.inputs?.contains { $0.dynamic == true && values[$0.key] != nil } == true
        let choices = needsChoices ? try choices(plugin, action, context) : [:]
        let inputs = try Self.inputs(action, values, choices: choices)
        let (change, outcome) = try PluginRunner.action(
            plugin, action: action, context: context, inputs: inputs, settings: settings, environment: environment
        )
        if let task = context.task?.id, action.target != .daily {
            do {
                try tasks.apply(change, of: plugin, to: task)
            } catch {
                // 外部のサービスは変わったあとなので、書けなかった内容が分かるようにする。
                throw ToddError(.failed, "\(plugin.name)の操作は終わりましたが、タスクに書けませんでした: \(Self.message(error))\(outcome.url.map { "\n\($0)" } ?? "")")
            }
        }
        var shown = outcome
        if action.target == .daily { shown.prompt = nil }
        return shown
    }

    // MARK: 完了

    /// 選んだチェックボックスの処理を、完了にする前に行う。
    ///
    /// `stop` のプラグインが失敗したら、投げて完了を止める。`continue` の失敗は、理由を返して続ける。
    @discardableResult
    public func complete(_ ids: [String], plugins selected: [String]) throws -> [String] {
        let enabled = Self.enabled(catalog, try configurations())
        var warnings: [String] = []
        // 止めるものを先に動かし、失敗したときに、ほかのサービスを変えないようにする。
        let plugins = enabled.filter { selected.contains($0.id) && $0.manifest.completion != nil }
            .sorted { ($0.manifest.completion?.onFailure == .continue ? 1 : 0) < ($1.manifest.completion?.onFailure == .continue ? 1 : 0) }
        if let missing = selected.first(where: { id in !plugins.contains { $0.id == id } }) {
            throw ToddError(.failed, "完了のときの操作がある、有効なプラグインではありません: \(Plugin.visible(missing))")
        }
        for plugin in plugins {
            let completion = plugin.manifest.completion!
            for id in ids {
                guard Self.matches(try tasks.dataKeys(of: id), when: completion.when) else { continue }
                do {
                    let change = try PluginRunner.complete(plugin, task: try tasks.pluginTask(id), settings: try settings(plugin), environment: environment)
                    try tasks.apply(change, of: plugin, to: id)
                } catch {
                    let message = "\(plugin.name)の「\(completion.label)」に失敗しました: \(Self.message(error))"
                    guard completion.onFailure == .continue else { throw ToddError(.failed, message) }
                    warnings.append(message)
                    _ = try? tasks.addLog(id, from: plugin.name, TimelineStore.singleLine(message, limit: 500))
                }
            }
        }
        return warnings
    }

    // MARK: 表示

    /// タスクを開いたときや、定期取得で呼ぶ。失敗は記録し、投げない。
    public func refreshView(_ plugin: Plugin, tasks ids: [String], replacingAll: Bool = false) throws {
        guard !ids.isEmpty || replacingAll else { return }
        let records = try PluginRecords(paths: tasks.paths)
        do {
            var targets: [PluginTask] = []
            for id in ids {
                guard var task = try? tasks.pluginTask(id) else { continue }
                // まとめて渡すときは、本文を省いて小さくする。
                if ids.count > 1 { task.sections = nil }
                targets.append(task)
            }
            let response = targets.isEmpty ? (displays: [:], data: [:])
                : try PluginRunner.view(plugin, tasks: targets, settings: try settings(plugin), environment: environment)
            try records.save(response.displays, of: plugin.id, for: ids, replacingAll: replacingAll)
            for task in targets {
                guard let data = response.data[task.id] else { continue }
                try tasks.applyView(data, of: plugin, to: task)
            }
            try records.clearFailure(of: plugin.id)
        } catch {
            let message = Self.message(error)
            try records.save(error: message, of: plugin.id, for: ids)
            try records.record(failure: message, of: plugin.id, at: now())
        }
        ChangeNotification.post()
    }

    /// 定期取得の時刻が来たプラグインの表示を、未完了のタスクについて取り直す。
    public func refreshDueViews() throws {
        let enabled = Self.enabled(catalog, try configurations()).filter { $0.manifest.view?.refreshes.contains(.interval) == true }
        guard !enabled.isEmpty else { return }
        let records = try PluginRecords(paths: tasks.paths)
        let open = try tasks.snapshot().allItems.filter { !$0.isDone }.sorted(by: TaskItem.precedes).map(\.id)
        for plugin in enabled where try records.claimRefresh(of: plugin.id, interval: plugin.interval, now: now()) {
            let targets = try open.filter { Self.shows(plugin, keys: try tasks.dataKeys(of: $0), on: .interval) }
            // 終わらない実行にしないように、1回に渡す数を限る。
            try refreshView(plugin, tasks: Array(targets.prefix(200)), replacingAll: true)
        }
    }

    // MARK: 出来事

    /// まだ知らせていない出来事を、順に知らせる。GUIとCLIが同時に呼んでも、1つずつ知らせる。
    public func deliverEvents() throws {
        guard let claim = try AppClaim(tasks.paths.locks.appending(path: "plugin-outbox.lock")) else { return }
        defer { withExtendedLifetime(claim) {} }
        let records = try PluginRecords(paths: tasks.paths)
        var delivered = false
        while let event = try records.takeEvent() {
            guard let plugin = catalog[event.plugin], try configurations()[plugin.id]?.enabled == true else { continue }
            delivered = true
            do {
                let change = try PluginRunner.event(
                    plugin, event: event.event, occurredAt: event.occurredAt, task: event.task,
                    settings: try settings(plugin), environment: environment
                )
                if event.event != .deleted { try tasks.apply(change, of: plugin, to: event.task.id) }
                try records.clearFailure(of: plugin.id)
            } catch {
                let message = "\(event.event.label)の通知に失敗しました: \(Self.message(error))"
                try records.record(failure: message, of: plugin.id, at: now())
                _ = try? tasks.addLog(event.task.id, from: plugin.name, TimelineStore.singleLine(message, limit: 500))
            }
        }
        if delivered { ChangeNotification.post() }
    }

    private static func message(_ error: any Error) -> String {
        TimelineStore.plain((error as? ToddError)?.message ?? "\(error)", limit: 1000)
    }
}
