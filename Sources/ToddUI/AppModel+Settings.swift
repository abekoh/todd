import AppKit
import ToddCore

/// 設定画面の操作
extension AppModel {
    /// TODDが使う外部のコマンドと、その場所
    struct RequiredCommand: Identifiable, Equatable {
        let name: String
        let purpose: String
        /// 見つからなければ `nil`
        let path: String?
        var id: String { name }
    }

    var configuration: Configuration { snapshot?.configuration ?? Configuration() }
    var appearance: AppearanceConfiguration { configuration.appearance }

    func configure(_ change: @escaping @Sendable (inout Configuration) -> Void) { run { try $0.updateConfiguration(change) } }

    /// 一覧で並べ替えた結果を保存する。
    func moveGroups(from source: IndexSet, to destination: Int) {
        let groups = configuration.groups
        guard let index = source.first, groups.indices.contains(index), destination != index, destination != index + 1 else { return }
        let id = groups[index].id, target = groups.indices.contains(destination) ? groups[destination].id : nil
        run { try $0.moveGroup(id, before: target) }
    }

    /// タイムラインのタブをドラッグで並べ替えた結果を、すべてのMacで使うように保存する。
    func moveTimelineTab(_ id: String, to target: String) {
        let shown = timeline.defaultTabs
        guard id != target, shown.contains(id), shown.contains(target) else { return }
        configure { $0.moveTimelineTab(id, to: target, shown: shown) }
    }

    func saveType(_ type: TypeDefinition, isNew: Bool) { run { try isNew ? $0.addType(type) : $0.updateType(type) } }
    func deleteType(_ id: String) { run { try $0.deleteType(id) } }

    /// タイムラインのプラグインを、すべてのMacで有効か無効にする。
    func enable(_ plugin: Plugin, _ isEnabled: Bool) { run { try $0.enablePlugin(plugin.id, isEnabled) } }

    /// プラグインの設定を変える。`text` が `nil` なら既定に戻す。
    func setPlugin(_ plugin: Plugin, _ key: String, to text: String?) { run { try $0.setPlugin(plugin, key, to: text) } }

    // MARK: プラグインの取り込み

    /// 取り込む前に、オーナーに見せるもの
    struct PluginImport: Identifiable {
        let id = UUID()
        let candidates: [PluginInstaller.Candidate]
    }

    /// 更新に使う、取り込み元。なければ `nil`。
    func pluginSource(_ id: String) async -> URL? { await attempt { PluginInstaller(tasks: $0).source(of: id) } ?? nil }

    /// フォルダにあるプラグインを調べる。`id` を指定すると、更新するものだけに絞る。
    func findPlugins(in folder: URL, updating id: String? = nil) async -> PluginImport? {
        await attempt { store in
            let installer = PluginInstaller(tasks: store)
            return PluginImport(candidates: try id.map { [try installer.update(of: $0, from: folder)] } ?? installer.candidates(in: folder))
        }
    }

    /// 選んだものを取り込む。1つに失敗しても、残りは取り込む。
    func install(_ candidates: [PluginInstaller.Candidate]) async {
        do {
            let failures = try await service.performAside { store -> [String] in
                let installer = PluginInstaller(tasks: store)
                var failures: [String] = []
                for candidate in candidates {
                    do {
                        try installer.install(candidate)
                    } catch {
                        failures.append("\(candidate.name): \((error as? ToddError)?.message ?? error.localizedDescription)")
                    }
                }
                return failures
            }
            if !failures.isEmpty { throw ToddError(.failed, failures.joined(separator: "\n")) }
        } catch {
            report(error)
        }
        await reloadPlugins()
    }

    func removePlugin(_ id: String) async {
        await attempt { try PluginInstaller(tasks: $0).remove(id) }
        await reloadPlugins()
    }

    func reloadPlugins() async {
        await timeline.reloadCatalog()
        await chat.reloadPlugins()
    }

    // MARK: 開閉と表示

    var showsTimeline: Bool { layout.showTimeline ?? true }
    var collapsedSections: Set<String> { layout.collapsedSections ?? SectionFolding.standard }
    /// 閉じている行。Doneは、オーナーが開くまで閉じておく。
    var collapsedRows: Set<String> { layout.collapsedRows ?? ["group:done"] }

    func showTimeline(_ isShown: Bool) { changeLayout { $0.showTimeline = isShown } }

    func collapseSections(_ names: Set<String>, _ isCollapsed: Bool) {
        changeLayout { layout in
            let current = layout.collapsedSections ?? SectionFolding.standard
            layout.collapsedSections = isCollapsed ? current.union(names) : current.subtracting(names)
        }
    }

    /// 1つでも開いていればすべて閉じ、そうでなければ開く。Frontmatterは、ふだん使わないので変えない。
    func toggleAllSections() {
        let all = Set(FixedSection.allCases.map(\.rawValue) + (selectedTask?.outputs.isEmpty == false ? [SectionFolding.outputs] : []))
        collapseSections(all, !all.isSubset(of: collapsedSections))
    }

    func setRow(_ key: String, isStored: Bool) {
        changeLayout { layout in
            var rows = layout.collapsedRows ?? ["group:done"]
            if isStored { rows.insert(key) } else { rows.remove(key) }
            layout.collapsedRows = rows
        }
    }

    func requiredCommands(in environment: [String: String]) -> [RequiredCommand] {
        var commands = [("claude", "Claude Codeのチャットと作業"), ("codex", "Codexのチャットと作業"), ("git", "リポジトリでの作業"), ("ghq", "リポジトリの一覧と取得")]
        for plugin in timeline.catalog.timeline + chat.terminalPlugins {
            for name in plugin.manifest.requires ?? [] where !commands.contains(where: { $0.0 == name }) {
                commands.append((name, "\(plugin.name)プラグイン"))
            }
        }
        return commands.map { RequiredCommand(name: $0.0, purpose: $0.1, path: AgentEnvironment.locate($0.0, in: environment)) }
    }

    func integrations(in environment: [String: String]) -> Integrations { Integrations(environment: environment, cli: ChatController.bundledCLI) }

    /// 環境変数で保存先を決めているときは、記録を変えても使われない。
    var canChangeDataRoot: Bool { ProcessInfo.processInfo.environment["TODD_DATA_DIR"] == nil }

    /// 保存先を変え、新しい保存先で開き直す。
    func changeDataRoot(to folder: URL) {
        do {
            try ToddPaths.setDataRoot(folder.path)
            try Self.relaunchAfterQuitting()
        } catch {
            return report(error)
        }
        NSApp.terminate(nil)
    }

    /// 2つのアプリが同時に動かないように、終了を待ってから開く。
    private static func relaunchAfterQuitting() throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [
            "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"",
            "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
