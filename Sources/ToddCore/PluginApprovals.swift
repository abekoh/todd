import Foundation

/// オーナーがこのMacで有効にしたプラグインと、そのときの設定。
///
/// 取得した内容はAIからも読める。`config.yaml` はAIや別の端末からも書き換えられるので、
/// そこに書かれただけでは取得を始めず、設定が変わったときも、オーナーが認めるまで止める。
public struct PluginApprovals: Sendable {
    public enum State: Equatable, Sendable {
        case disabled, enabled
        /// 有効にしたあとで、設定がほかから変えられた
        case changed
    }

    private let folder: URL
    private let lock: URL
    private var url: URL { folder.appending(path: "plugins.json") }

    public init(paths: ToddPaths) {
        folder = ToddPaths.protectedSettings(paths.localRoot)
        lock = folder.appending(path: "plugins.lock")
    }

    /// キーはプラグインのID、値は有効にしたときの設定。
    public func read() throws -> [String: [String: String]] {
        guard let data = try Files.readIfExists(url) else { return [:] }
        do {
            return try JSONDecoder().decode([String: [String: String]].self, from: data)
        } catch {
            throw ToddError(.failed, "\(url.path) を読み取れません: \(error)")
        }
    }

    public static func state(
        _ id: String, _ approvals: [String: [String: String]], _ configuration: [String: PluginConfiguration]
    ) -> State {
        guard let approved = approvals[id] else { return .disabled }
        return approved == configuration[id]?.settings ?? [:] ? .enabled : .changed
    }

    public func approve(_ id: String, _ configuration: PluginConfiguration?) throws {
        try update { $0[id] = configuration?.settings ?? [:] }
    }

    /// 設定を変える。`text` が `nil` なら既定に戻す。
    ///
    /// 有効なままオーナーが変えた設定は、あらためて確認しない。チャットのAIが変えたときは、オーナーの確認を待つ。
    /// 端末のプラグインでは、切り替えの操作をするまで反映しない。
    public func change(_ plugin: Plugin, _ key: String, to text: String?, in store: TaskStore, isOwner: Bool) throws {
        guard let setting = plugin.manifest.settings?.first(where: { $0.key == key }) else {
            let known = (plugin.manifest.settings ?? []).map(\.key).joined(separator: "、")
            throw ToddError(.notFound, "設定が見つかりません: \(key)(\(known))")
        }
        let text = try text.map { try setting.parse($0).text }
        let state = Self.state(plugin.id, try read(), try store.configuration().plugins)
        try store.updateConfiguration { $0.plugins[plugin.id, default: PluginConfiguration()].settings[key] = text }
        // 同時にほかから変えられた設定まで認めないように、承認済みの設定に、この変更だけを加える。
        guard plugin.manifest.type == .timeline, state == .enabled, isOwner, var approved = try read()[plugin.id] else { return }
        approved[key] = text
        try approve(plugin.id, PluginConfiguration(settings: approved))
    }

    public func revoke(_ id: String) throws { try update { $0[id] = nil } }

    private func update(_ change: (inout [String: [String: String]]) -> Void) throws {
        try FileLock.withLock(at: lock) {
            var approvals = try read()
            change(&approvals)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try Files.write(encoder.encode(approvals), to: url, temporary: folder)
        }
        ChangeNotification.post()
    }
}
