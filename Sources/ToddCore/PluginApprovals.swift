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
