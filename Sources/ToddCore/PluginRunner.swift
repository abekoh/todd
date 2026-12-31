import Foundation

/// プラグインが返す1件。
struct FetchedItem: Decodable {
    let externalId: String
    let occurredAt: Date
    let title: String
    let summary: String?
    let author: String?
    let url: String?
}

struct FetchResult {
    let items: [FetchedItem]
    /// Logsに書く、IssueやPRの節目の出来事
    var events: [ExternalEvent] = []
    /// プラグインが決めた形のJSON
    let cursor: String?
    /// 1回で取りきれず、続きがあるか
    let hasMore: Bool
}

/// プラグインを1回実行し、標準入出力でJSONを受け渡す。
enum PluginRunner {
    static func fetch(
        _ plugin: Plugin, settings: [String: PluginValue], cursor: String?, environment: [String: String], timeout: TimeInterval = 60
    ) throws -> FetchResult {
        try parse(run(plugin, input: try request(settings, cursor), environment, timeout))
    }

    private static func request(_ settings: [String: PluginValue], _ cursor: String?) throws -> Data {
        let settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        let cursor = try cursor.map { try JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) }
        return try JSONSerialization.data(withJSONObject: [
            "protocolVersion": PluginManifest.supportedProtocol, "method": "fetch",
            "settings": settings, "cursor": cursor ?? NSNull(),
        ])
    }

    static func parse(_ data: Data) throws -> FetchResult {
        struct Response: Decodable { let items: [FetchedItem], events: [ExternalEvent]?, hasMore: Bool? }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let response = try decoder.decode(Response.self, from: data)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let cursor = try object?["cursor"].flatMap { value -> String? in
                if value is NSNull { return nil }
                return String(decoding: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), as: UTF8.self)
            }
            return FetchResult(items: response.items, events: response.events ?? [], cursor: cursor, hasMore: response.hasMore ?? false)
        } catch {
            throw ToddError(.failed, "プラグインの応答を読み取れません: \(error)")
        }
    }

    static func run(_ plugin: Plugin, input: Data, _ environment: [String: String], _ timeout: TimeInterval) throws -> Data {
        for command in plugin.manifest.requires ?? [] where AgentEnvironment.locate(command, in: environment) == nil {
            throw ToddError(.failed, "\(command) コマンドが見つかりません\(plugin.manifest.setup.map { "。\($0)" } ?? "")")
        }
        let result = try Command.run(
            plugin.executable.path, [], environment: environment.filter { !$0.key.hasPrefix("TODD_") }, input: input,
            folder: plugin.folder, timeout: timeout
        )
        guard result.status == 0 else {
            let message = String(decoding: result.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToddError(.failed, message.isEmpty ? "終了コード \(result.status) で終わりました" : String(message.suffix(1000)))
        }
        return result.output
    }
}
