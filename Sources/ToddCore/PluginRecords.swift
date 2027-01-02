import Foundation
import GRDB

/// 表示の取得結果と、まだ知らせていない出来事。どちらもこのMacだけの記録で、`state.sqlite` に置く。
public struct PluginRecords: Sendable {
    /// 1つのタスクの、1つのプラグインの表示
    public struct View: Equatable, Sendable {
        public let plugin: String
        public let task: String
        public let display: PluginDisplay
        /// 取得に失敗した理由
        public let error: String?
    }

    public struct Failure: Codable, Equatable, Sendable, FetchableRecord {
        public let plugin: String
        public let message: String
        public let occurredAt: Date
    }

    struct Event {
        let sequence: Int64
        let plugin: String
        let event: PluginManifest.Event
        let task: PluginTask
        let occurredAt: Date
    }

    private let queue: DatabaseQueue

    public init(paths: ToddPaths) throws { queue = try StateDatabase.open(paths.state) }

    static func register(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("plugin_extensions") { db in
            try db.create(table: "plugin_views") { table in
                table.column("plugin", .text).notNull()
                table.column("task", .text).notNull()
                table.column("content", .text).notNull()
                table.column("error", .text)
                table.primaryKey(["plugin", "task"])
            }
            // 定期取得の時刻
            try db.create(table: "plugin_view_attempts") { table in
                table.primaryKey("plugin", .text)
                table.column("attemptedAt", .datetime).notNull()
            }
            try db.create(table: "plugin_outbox") { table in
                table.autoIncrementedPrimaryKey("sequence")
                table.column("plugin", .text).notNull()
                table.column("event", .text).notNull()
                table.column("task", .text).notNull()
                table.column("occurredAt", .datetime).notNull()
            }
            try db.create(table: "plugin_failures") { table in
                table.primaryKey("plugin", .text)
                table.column("message", .text).notNull()
                table.column("occurredAt", .datetime).notNull()
            }
        }
    }

    // MARK: 出来事

    /// 受け取るプラグインがあれば、記録する。渡す内容は、この時点のものにする。削除したタスクは、後からは読めない。
    static func enqueue(_ event: PluginManifest.Event, _ file: TaskFile, _ snapshot: TaskSnapshot, paths: ToddPaths, now: Date) throws {
        // プラグインを取り込んでいなくても読めるように、フォルダの一覧より先に、有効なものがあるかを見る。
        let configuration = snapshot.configuration.plugins
        guard configuration.values.contains(where: { $0.enabled == true }) else { return }
        let subscribers = PluginCatalog(paths: paths).timeline.filter {
            configuration[$0.id]?.enabled == true && $0.manifest.events?.contains(event) == true
        }
        guard !subscribers.isEmpty else { return }
        let task = PluginTask(file, snapshot)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try StateDatabase.open(paths.state).write { db in
            for plugin in subscribers {
                try db.execute(sql: "INSERT INTO plugin_outbox (plugin, event, task, occurredAt) VALUES (?, ?, ?, ?)", arguments: [
                    plugin.id, event.rawValue, String(decoding: try encoder.encode(task.limited(to: plugin)), as: UTF8.self), now,
                ])
            }
        }
    }

    /// 記録がまだないMacでは、調べるためにファイルを作らない。
    public static func hasPendingEvents(_ paths: ToddPaths) -> Bool {
        FileManager.default.fileExists(atPath: paths.state.path) && (try? PluginRecords(paths: paths).hasPendingEvents()) == true
    }

    func hasPendingEvents() throws -> Bool {
        try queue.read { try Int.fetchOne($0, sql: "SELECT 1 FROM plugin_outbox LIMIT 1") != nil }
    }

    /// 古い順に1件を取り出して消す。失敗しても、知らせ直さない。外部のサービスに同じ変更が重ならないようにするためである。
    func takeEvent() throws -> Event? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        while true {
            let (found, event) = try queue.write { db -> (Bool, Event?) in
                guard let row = try Row.fetchOne(db, sql: "SELECT * FROM plugin_outbox ORDER BY sequence LIMIT 1") else { return (false, nil) }
                let sequence: Int64 = row["sequence"]
                try db.execute(sql: "DELETE FROM plugin_outbox WHERE sequence = ?", arguments: [sequence])
                guard let type = PluginManifest.Event(rawValue: row["event"]),
                      let task = try? decoder.decode(PluginTask.self, from: Data((row["task"] as String).utf8)) else { return (true, nil) }
                return (true, Event(sequence: sequence, plugin: row["plugin"], event: type, task: task, occurredAt: row["occurredAt"]))
            }
            if event != nil || !found { return event }
        }
    }

    // MARK: 失敗

    func record(failure message: String, of plugin: String, at date: Date = Date()) throws {
        try queue.write {
            try $0.execute(sql: "INSERT OR REPLACE INTO plugin_failures (plugin, message, occurredAt) VALUES (?, ?, ?)", arguments: [plugin, message, date])
        }
    }

    /// 通知や表示の、最後の失敗
    public func failure(of plugin: String) throws -> Failure? {
        try queue.read { try Failure.fetchOne($0, sql: "SELECT * FROM plugin_failures WHERE plugin = ?", arguments: [plugin]) }
    }

    func clearFailure(of plugin: String) throws {
        try queue.write { try $0.execute(sql: "DELETE FROM plugin_failures WHERE plugin = ?", arguments: [plugin]) }
    }

    // MARK: 表示

    public func views() throws -> [View] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM plugin_views ORDER BY plugin, task").compactMap { row in
                guard let display = try? JSONDecoder().decode(PluginDisplay.self, from: Data((row["content"] as String).utf8)) else { return nil }
                return View(plugin: row["plugin"], task: row["task"], display: display, error: row["error"])
            }
        }
    }

    /// `tasks` の表示を置き換える。`all` なら、ほかのタスクの分は消す。
    func save(_ displays: [String: PluginDisplay], of plugin: String, for tasks: [String], replacingAll all: Bool) throws {
        try queue.write { db in
            if all { try db.execute(sql: "DELETE FROM plugin_views WHERE plugin = ?", arguments: [plugin]) }
            for task in tasks {
                try db.execute(sql: "DELETE FROM plugin_views WHERE plugin = ? AND task = ?", arguments: [plugin, task])
                guard let display = displays[task], !display.isEmpty else { continue }
                try db.execute(sql: "INSERT INTO plugin_views (plugin, task, content) VALUES (?, ?, ?)", arguments: [
                    plugin, task, String(decoding: try JSONEncoder().encode(display), as: UTF8.self),
                ])
            }
        }
    }

    /// 失敗の理由を残す。前に取得した内容は、そのまま見せる。
    func save(error: String, of plugin: String, for tasks: [String]) throws {
        try queue.write { db in
            for task in tasks {
                try db.execute(sql: """
                    INSERT INTO plugin_views (plugin, task, content, error) VALUES (?, ?, '{}', ?)
                    ON CONFLICT (plugin, task) DO UPDATE SET error = excluded.error
                    """, arguments: [plugin, task, error])
            }
        }
    }

    /// 定期取得の時刻が来ていれば、記録して `true` を返す。GUIのタイマーが重なっても、1度だけになる。
    func claimRefresh(of plugin: String, interval: TimeInterval, now: Date) throws -> Bool {
        try queue.write { db in
            if let last = try Date.fetchOne(db, sql: "SELECT attemptedAt FROM plugin_view_attempts WHERE plugin = ?", arguments: [plugin]),
               now.timeIntervalSince(last) < interval { return false }
            try db.execute(sql: "INSERT OR REPLACE INTO plugin_view_attempts (plugin, attemptedAt) VALUES (?, ?)", arguments: [plugin, now])
            return true
        }
    }
}
