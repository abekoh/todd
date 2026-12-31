import Foundation

/// 以前の版がMacごとに記録していた設定を、`config.yaml` に移す。アプリの起動時に呼ぶ。
///
/// 先に移したMacの内容を、あとのMacで上書きしないように、まだ書かれていない項目だけを移す。
/// 書き込めなければ古い記録を残し、次の起動でやり直す。
public struct SettingsMigration {
    private static let sectionsKey = "collapsedSections", rowsKey = "collapsedRows", timelineKey = "showsTimeline"

    private let tasks: TaskStore
    private let defaults: UserDefaults
    private var folder: URL { ToddPaths.protectedSettings(tasks.paths.localRoot) }
    private var approvals: URL { folder.appending(path: "plugins.json") }
    private var terminal: URL { folder.appending(path: "terminal.json") }

    public init(tasks: TaskStore, defaults: UserDefaults) { (self.tasks, self.defaults) = (tasks, defaults) }

    public func run() throws {
        let approved = try read([String: [String: String]].self, approvals)
        let choice = try read(TerminalSelection.Choice.self, terminal)
        let sections = defaults.string(forKey: Self.sectionsKey), rows = defaults.stringArray(forKey: Self.rowsKey)
        let showsTimeline = defaults.object(forKey: Self.timelineKey) as? Bool

        try keepTerminalInUse(choice)
        try tasks.updateConfiguration { configuration in
            if let approved { enable(approved, &configuration) }
            if configuration.terminal == nil { configuration.terminal = choice?.plugin }
            if configuration.layout.collapsedSections == nil {
                configuration.layout.collapsedSections = sections.map { Set($0.split(separator: ",").map(String.init)) }
            }
            if configuration.layout.collapsedRows == nil { configuration.layout.collapsedRows = rows.map(Set.init) }
            if configuration.layout.showTimeline == nil { configuration.layout.showTimeline = showsTimeline }
        }

        for file in [approvals, terminal] where FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        for key in [Self.sectionsKey, Self.rowsKey, Self.timelineKey] { defaults.removeObject(forKey: key) }
    }

    /// 無効なことも書き、別のMacの移行で有効に戻らないようにする。
    /// 有効にしたあとで設定が変わったものは、取得を止めて確認を待っていたので、有効として移さない。
    private func enable(_ approved: [String: [String: String]], _ configuration: inout Configuration) {
        for id in Set(approved.keys).union(PluginCatalog(paths: tasks.paths).timeline.map(\.id)) {
            var plugin = configuration.plugins[id] ?? PluginConfiguration()
            guard plugin.enabled == nil else { continue }
            plugin.enabled = approved[id] == plugin.settings
            configuration.plugins[id] = plugin
        }
    }

    /// 以前の版が起動したAIは動き続けているので、そのプラグインを使用中とする。選んだ記録がなければ、既定のhc版で動いている。
    private func keepTerminalInUse(_ choice: TerminalSelection.Choice?) throws {
        let selection = TerminalSelection(tasks: tasks)
        guard try !selection.hasRecord() else { return }
        if let choice {
            try selection.begin(choice)
        } else if FileManager.default.fileExists(atPath: tasks.paths.state.path), try !ChatStore(paths: tasks.paths).tabs().isEmpty {
            try selection.begin(.init(plugin: TerminalSelection.standard, settings: [:]))
        }
    }

    private func read<Value: Decodable>(_ type: Value.Type, _ url: URL) throws -> Value? {
        guard let data = try Files.readIfExists(url) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ToddError(.failed, "\(url.path) を読み取れません: \(error)")
        }
    }
}
