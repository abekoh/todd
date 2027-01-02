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
        let cursor = try cursor.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        return try request("fetch", settings, Fetch(cursor: cursor ?? .null))
    }

    private struct Fetch: Encodable { let cursor: JSONValue }

    /// どの要求にも `protocolVersion`、`method`、`settings` を入れ、`method` ごとの項目を並べる。
    private struct Request<Body: Encodable>: Encodable {
        let method: String
        let settings: [String: PluginValue]
        let body: Body

        private enum Key: String, CodingKey { case protocolVersion, method, settings }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(PluginManifest.supportedProtocol, forKey: .protocolVersion)
            try container.encode(method, forKey: .method)
            try container.encode(settings, forKey: .settings)
            try body.encode(to: encoder)
        }
    }

    private static func request(_ method: String, _ settings: [String: PluginValue], _ body: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Request(method: method, settings: settings, body: body))
    }

    private static func call<Response: Decodable>(
        _ plugin: Plugin, _ method: String, _ body: some Encodable, settings: [String: PluginValue], environment: [String: String],
        timeout: TimeInterval, as type: Response.Type = Response.self
    ) throws -> Response {
        let data = try run(plugin, input: try request(method, settings, body), environment, timeout)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw ToddError(.failed, "プラグインの応答を読み取れません: \(error)")
        }
    }

    static func choices(
        _ plugin: Plugin, action: PluginManifest.Action, context: PluginContext, settings: [String: PluginValue],
        environment: [String: String], timeout: TimeInterval = 30
    ) throws -> [String: [PluginChoice]] {
        struct Body: Encodable { let action: String, task: PluginTask?, note: PluginContext.Note?, daily: PluginContext.Daily? }
        struct Response: Decodable { let choices: [String: [PluginChoice]] }
        let body = Body(action: action.id, task: context.task?.limited(to: plugin), note: context.note, daily: context.daily)
        let response = try call(plugin, "choices", body, settings: settings, environment: environment, timeout: timeout, as: Response.self)
        return response.choices.mapValues { choices in
            choices.prefix(500).map { PluginChoice(value: TimelineStore.singleLine($0.value, limit: 500), label: TimelineStore.singleLine($0.label, limit: 100)) }
                .filter { !$0.value.isEmpty }
        }
    }

    /// ボタン、完了のチェックボックス、出来事の通知の応答
    private struct Response: Decodable {
        let change: PluginChange
        let outcome: PluginOutcome

        init(from decoder: any Decoder) throws {
            change = try PluginChange(from: decoder)
            outcome = try PluginOutcome(from: decoder)
        }
    }

    static func action(
        _ plugin: Plugin, action: PluginManifest.Action, context: PluginContext, inputs: [String: PluginValue],
        settings: [String: PluginValue], environment: [String: String], timeout: TimeInterval = 60
    ) throws -> (PluginChange, PluginOutcome) {
        struct Body: Encodable {
            let action: String, target: String, inputs: [String: PluginValue]
            let task: PluginTask?, note: PluginContext.Note?, daily: PluginContext.Daily?
        }
        let body = Body(
            action: action.id, target: action.target.rawValue, inputs: inputs, task: context.task?.limited(to: plugin),
            note: context.note, daily: context.daily
        )
        let response = try call(plugin, "action", body, settings: settings, environment: environment, timeout: timeout, as: Response.self)
        return (response.change, response.outcome.cleaned)
    }

    static func complete(
        _ plugin: Plugin, task: PluginTask, settings: [String: PluginValue], environment: [String: String], timeout: TimeInterval = 60
    ) throws -> PluginChange {
        struct Body: Encodable { let task: PluginTask }
        return try call(plugin, "complete", Body(task: task.limited(to: plugin)), settings: settings, environment: environment, timeout: timeout, as: Response.self).change
    }

    static func event(
        _ plugin: Plugin, event: PluginManifest.Event, occurredAt: Date, task: PluginTask, settings: [String: PluginValue],
        environment: [String: String], timeout: TimeInterval = 60
    ) throws -> PluginChange {
        struct Event: Encodable { let type: PluginManifest.Event, occurredAt: Date }
        struct Body: Encodable { let event: Event, task: PluginTask }
        let body = Body(event: Event(type: event, occurredAt: occurredAt), task: task.limited(to: plugin))
        return try call(plugin, "event", body, settings: settings, environment: environment, timeout: timeout, as: Response.self).change
    }

    static func view(
        _ plugin: Plugin, tasks: [PluginTask], settings: [String: PluginValue], environment: [String: String], timeout: TimeInterval = 60
    ) throws -> (displays: [String: PluginDisplay], data: [String: [String: JSONValue]]) {
        struct Body: Encodable { let tasks: [PluginTask] }
        struct Response: Decodable {
            struct Task: Decodable { let id: String, badge: String?, rows: [PluginDisplay.Row]?, frontmatter: [String: JSONValue]? }
            let tasks: [Task]
        }
        let response = try call(plugin, "view", Body(tasks: tasks.map { $0.limited(to: plugin) }), settings: settings, environment: environment, timeout: timeout, as: Response.self)
        return (
            Dictionary(response.tasks.map { ($0.id, PluginDisplay(badge: $0.badge, rows: $0.rows).cleaned) }, uniquingKeysWith: { $1 }),
            Dictionary(response.tasks.compactMap { task in task.frontmatter.map { (task.id, $0) } }, uniquingKeysWith: { $1 })
        )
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
