import Foundation

/// このMacに追加するプラグインの取り込み、更新、削除。
public struct PluginInstaller: Sendable {
    /// 取り込み元で見つけたもの
    public struct Candidate: Identifiable, Equatable, Sendable {
        public let folder: URL
        /// 読み込めなければ `nil`
        public let plugin: Plugin?
        /// 取り込めない理由
        public fileprivate(set) var error: String?
        /// 同じ `id` を取り込み済みなら、その版
        public fileprivate(set) var installedVersion: String?
        /// 取り込むとすぐに起こること
        public fileprivate(set) var notice: String?

        public var id: String { folder.path }
        public var canInstall: Bool { plugin != nil && error == nil }
        /// 読み込めなければ、フォルダの名前
        public var name: String { plugin?.name ?? Plugin.visible(folder.lastPathComponent) }
        /// 版。上書きするときは、変化も見せる。
        public var version: String {
            guard let plugin else { return "" }
            guard let installedVersion else { return plugin.displayVersion }
            return installedVersion == plugin.displayVersion ? "\(installedVersion)(同じ版を上書き)" : "\(installedVersion) → \(plugin.displayVersion)"
        }
        public var requires: [String] { (plugin?.manifest.requires ?? []).map { TimelineStore.singleLine($0, limit: 100) } }
    }

    private let tasks: TaskStore
    private var plugins: URL { tasks.paths.plugins }
    /// 取り込み元を書き換えられると、次の更新で別のものを取り込んでしまう。AIが確認なしで書き込める場所には置かない。
    private var settings: URL { ToddPaths.protectedSettings(tasks.paths.localRoot) }
    private var record: URL { settings.appending(path: "plugin-sources.json") }

    public init(tasks: TaskStore) { self.tasks = tasks }

    // MARK: 調べる

    /// 指定したフォルダにあるプラグイン。取り込めないものは、理由を付けて返す。
    public func candidates(in folder: URL) throws -> [Candidate] {
        let configuration = try tasks.configuration(), inUse = try terminalsInUse()
        var found: Set<String> = []
        let catalog = PluginCatalog(paths: tasks.paths)
        var claimed: [String: String] = [:]
        return try PluginCheck.sources(in: folder).map { source in
            let plugin: Plugin
            do {
                plugin = try Plugin(folder: source, isSource: true)
            } catch {
                return Candidate(folder: source, plugin: nil, error: TimelineStore.plain((error as? ToddError)?.message ?? "\(error)", limit: 1000))
            }
            var candidate = Candidate(folder: source, plugin: plugin)
            let installed = destination(plugin.id), current = try? Plugin(folder: installed)
            if FileManager.default.fileExists(atPath: installed.path) { candidate.installedVersion = current?.displayVersion ?? "読み込めない版" }
            if plugin.folder.path.hasPrefix(plugins.resolvingSymlinksInPath().path + "/") {
                candidate.error = "すでに取り込んだ場所にあります。作業用のフォルダを選んでください"
            } else if !found.insert(plugin.id).inserted {
                candidate.error = "同じid(\(plugin.id))のプラグインが、ほかのフォルダにもあります"
            } else if inUse.contains(plugin.id), plugin.manifest.type != .terminal {
                candidate.error = "AIの端末に使用中のプラグインを、別の種類のものには置き換えられません"
            } else {
                do {
                    try catalog.checkDataKeys(of: plugin)
                    if let key = plugin.dataKeys.first(where: { claimed[$0] != nil }) {
                        throw ToddError(.failed, "frontmatterの \(key) は、\(claimed[key]!)も使います")
                    }
                    for key in plugin.dataKeys { claimed[key] = plugin.name }
                } catch {
                    candidate.error = (error as? ToddError)?.message ?? "\(error)"
                }
            }
            var notices = plugin.extensionSummary
            // idが同じだけの別のものと、気付かずに入れ替えないようにする。
            if let current, current.name != plugin.name { notices.append("取り込み済みの「\(current.name)」(id: \(plugin.id))と入れ替わります") }
            switch plugin.manifest.type {
            case .timeline where configuration.plugins[plugin.id]?.enabled == true:
                notices.append(current == nil ? "共有の設定ですでに有効なので、取り込むとすぐに取得を始めます" : "有効なので、次の取得から新しい版が動きます")
            case .terminal where inUse.contains(plugin.id):
                notices.append(current == nil ? "共有の設定で選ばれているので、取り込むとAIの端末に使います" : "AIの端末に使用中なので、すぐに新しい版が動きます")
            default: break
            }
            candidate.notice = notices.isEmpty ? nil : notices.joined(separator: "\n")
            return candidate
        }
    }

    /// 取り込み元の記録。記録がないか、なくなっていれば `nil`。
    public func source(of id: String) -> URL? {
        guard let path = (try? sources())?[id] else { return nil }
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.appending(path: "plugin.yaml").path) ? folder : nil
    }

    /// 更新で取り込み直すもの。
    public func update(of id: String, from folder: URL) throws -> Candidate {
        let candidates = try candidates(in: folder)
        if let candidate = candidates.first(where: { $0.plugin?.id == id }) { return candidate }
        if candidates.count == 1, let error = candidates[0].error { throw ToddError(.failed, error) }
        throw ToddError(.notFound, "選んだフォルダに、idが \(Plugin.visible(id)) のプラグインがありません")
    }

    // MARK: 変える

    /// 取り込む。同じ `id` のものがあれば置き換える。設定と、取得済みの項目は変えない。
    public func install(_ candidate: Candidate) throws {
        guard let plugin = candidate.plugin, candidate.canInstall else { throw ToddError(.failed, candidate.error ?? "取り込めないプラグインです") }
        try changing { staging in
            let copy = staging.appending(path: plugin.id, directoryHint: .isDirectory), destination = destination(plugin.id)
            try FileManager.default.copyItem(at: plugin.folder, to: copy)
            guard try Plugin(folder: copy).manifest == plugin.manifest else {
                throw ToddError(.failed, "\(plugin.name)の内容が、確認したあとに変わりました。もう一度選んでください")
            }
            try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
            // 途中で失敗しても、前のものか新しいもののどちらかが必ず残るように、1回の操作で入れ替える。
            let flag = FileManager.default.fileExists(atPath: destination.path) ? RENAME_SWAP : RENAME_EXCL
            guard renamex_np(copy.path, destination.path, UInt32(flag)) == 0 else {
                throw ToddError(.failed, "\(plugin.name)を置けませんでした: \(String(cString: strerror(errno)))")
            }
            var sources = try sources()
            sources[plugin.id] = plugin.folder.path
            try write(sources)
        }
    }

    /// 削除する。タイムラインの項目と、`config.yaml` の設定は残す。
    public func remove(_ id: String) throws {
        try changing { staging in
            let folder = destination(id)
            guard id.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,63}/) != nil, FileManager.default.fileExists(atPath: folder.path) else {
                throw PluginCatalog.bundledIDs.contains(id)
                    ? ToddError(.invalidInput, "TODDに同梱したプラグインは削除できません: \(id)")
                    : ToddError(.notFound, "追加したプラグインが見つかりません: \(Plugin.visible(id))")
            }
            // 動いているAIは、起動したプラグインでしか止められない。
            if try terminalsInUse().contains(id) {
                throw ToddError(.failed, "AIの端末に使用中のプラグインは削除できません。別のツールに切り替えてから削除してください")
            }
            try FileManager.default.moveItem(at: folder, to: staging.appending(path: id))
            var sources = try sources()
            sources[id] = nil
            try write(sources)
        }
    }

    private func destination(_ id: String) -> URL { plugins.appending(path: id, directoryHint: .isDirectory) }

    /// 使用中のものと、`config.yaml` で選ばれていて、これから切り替えるもの
    private func terminalsInUse() throws -> Set<String> {
        let selection = TerminalSelection(tasks: tasks)
        return try [selection.current().plugin, selection.configured().plugin]
    }

    /// 1つずつ変える。`staging` は、読み込みの対象にならない、同じディスクの一時フォルダ。
    private func changing(_ body: (URL) throws -> Void) throws {
        try FileLock.withLock(at: settings.appending(path: "plugins.lock")) {
            let staging = settings.appending(path: "plugin-staging", directoryHint: .isDirectory)
            // 前回の途中で終了していれば、残りを消す。
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            try body(staging)
        }
        ChangeNotification.post()
    }

    private func sources() throws -> [String: String] {
        guard let data = try Files.readIfExists(record) else { return [:] }
        // 読めなくても、更新のときに選び直せば済む。
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func write(_ sources: [String: String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try Files.write(encoder.encode(sources), to: record, temporary: settings)
    }
}
