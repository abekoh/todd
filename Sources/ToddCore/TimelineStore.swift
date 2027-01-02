import CryptoKit
import Foundation
import GRDB

/// タイムラインの1件と、オーナーが付けた印。
public struct TimelineEntry: Codable, Equatable, Identifiable, Sendable, FetchableRecord {
    public let id: String
    public let plugin: String
    /// 取得元のサービスでのID
    public let externalId: String
    public let occurredAt: Date
    public let title: String
    public let summary: String
    public let author: String?
    public let url: String?
    public let isFavorite: Bool
    /// Logsを記録したタスク。項目から新しく作ったタスクとは別に扱う。
    public var sourceTaskID: String? {
        guard plugin == "todd", let id = externalId.split(separator: ":").first, UUIDv7.isValid(String(id)) else { return nil }
        return String(id)
    }

    /// この項目から作ったタスク
    public let task: String?
}

/// プラグインの取得の状況。
public struct PluginStatus: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "plugin_cursors"

    let plugin: String
    var cursor: String?
    var attemptedAt: Date?
    public var fetchedAt: Date?
    public var failures = 0
    /// 最後の取得に失敗した理由。成功していれば `nil`。
    public var error: String?

    public func isDue(_ plugin: Plugin, at now: Date = Date()) -> Bool { nextAttempt(interval: plugin.interval) <= now }

    /// 次に取得する時刻。失敗が続く間は、間隔を最大1時間まで延ばす。
    func nextAttempt(interval: TimeInterval) -> Date {
        guard let attemptedAt else { return .distantPast }
        let backoff = interval * pow(2, Double(min(failures, 10)))
        return attemptedAt.addingTimeInterval(failures == 0 ? interval : max(interval, min(backoff, 3600)))
    }
}

/// タイムラインの記録と取得。GUIとCLIの両方が使う。
public final class TimelineStore: Sendable {
    /// 項目を残す期間。お気に入りは消さない。
    static let retention: TimeInterval = 30 * 24 * 3600
    /// お気に入りを外した記録などを残す期間。先に消すと、ほかのMacの古い記録で元に戻ってしまう。
    private static let markRetention: TimeInterval = 365 * 24 * 3600
    /// 間違えて外したお気に入りを戻せるように、期限の過ぎた項目も見せておく期間
    private static let undoPeriod: TimeInterval = 24 * 3600

    private let queue: DatabaseQueue
    private let locks: URL
    private let now: @Sendable () -> Date

    public init(paths: ToddPaths, now: @escaping @Sendable () -> Date = { Date() }) throws {
        queue = try StateDatabase.open(paths.state)
        locks = paths.locks
        self.now = now
    }

    // MARK: 読み取り

    /// タスクを読み直したあとに呼ぶ。Logsの日時は最初に取り込んだときの値を保つ。
    @discardableResult
    public func importLogs(from tasks: TaskStore, snapshot: TaskSnapshot, excluding sources: Set<String>) throws -> Bool {
        guard snapshot.configuration.showToddEvents else { return false }
        let date = now(), cutoff = date.addingTimeInterval(-Self.retention)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = tasks.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let existing = try queue.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT externalId, title FROM timeline_items WHERE plugin = 'todd'")
                .map { ($0["externalId"] as String, $0["title"] as String) })
        }
        var changes: [(String, Date, String, LogEntry)] = []
        for task in snapshot.allItems {
            var counts: [String: Int] = [:]
            // 一覧の読み込み後に別のプロセスが削除したタスクは飛ばす。
            let logs: [LogEntry]
            do { logs = try tasks.body(of: task.id).logs }
            catch let error as ToddError where error.code == .notFound { continue }
            for log in logs where log.from != "GitHub" && !sources.contains(log.from) {
                let digest = Data(SHA256.hash(data: Data(log.row.utf8))).base64EncodedString()
                let occurrence = counts[digest, default: 0] + 1
                counts[digest] = occurrence
                let key = "\(task.id):\(digest):\(occurrence)"
                guard existing[key] != task.title, let occurredAt = formatter.date(from: log.timestamp),
                      occurredAt >= cutoff || existing[key] != nil else { continue }
                changes.append((key, occurredAt, task.title, log))
            }
        }
        guard !changes.isEmpty else { return false }
        let changed = try queue.write { db in
            let before = db.totalChangesCount
            for (key, occurredAt, title, log) in changes {
                try db.execute(sql: """
                    INSERT INTO timeline_items (id, plugin, externalId, occurredAt, title, summary, author, updatedAt)
                    VALUES (?, 'todd', ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (plugin, externalId) DO UPDATE SET title = excluded.title, updatedAt = excluded.updatedAt
                    WHERE title != excluded.title
                    """, arguments: [UUIDv7.generate(), key, occurredAt, title, log.detail, log.from, date])
            }
            return db.totalChangesCount != before
        }
        if changed { ChangeNotification.post() }
        return changed
    }

    /// 新しい順の一覧。タスクが見えない項目は件数を制限する前に除く。
    public func entries(plugin: String? = nil, favoritesOnly: Bool = false, limit: Int? = nil, snapshot: TaskSnapshot? = nil) throws -> [TimelineEntry] {
        try queue.read { db in
            let cursor = try TimelineEntry.fetchCursor(db, sql: Self.select + """
                 WHERE (? IS NULL OR items.plugin = ?) AND (? = 0 OR isFavorite)
                    AND (occurredAt >= ? OR isFavorite OR favoriteAt >= ?)
                ORDER BY occurredAt DESC, items.id DESC
                """, arguments: [
                    plugin, plugin, favoritesOnly, now().addingTimeInterval(-Self.retention), now().addingTimeInterval(-Self.undoPeriod),
                ])
            var result: [TimelineEntry] = []
            while result.count != limit, let entry = try cursor.next() {
                if entry.plugin == "todd" {
                    guard let snapshot, snapshot.configuration.showToddEvents, let id = entry.sourceTaskID, snapshot[id] != nil else { continue }
                }
                result.append(entry)
            }
            return result
        }
    }

    /// IDの全体か、一意に決まる末尾4文字以上で探す。
    public func resolve(_ reference: String) throws -> TimelineEntry {
        guard reference.count >= 4, reference.wholeMatch(of: /[0-9A-Fa-f-]+/) != nil else {
            throw ToddError(.invalidInput, "項目はIDか、末尾4文字以上で指定してください: \(reference)")
        }
        let matches = try queue.read { db in
            try TimelineEntry.fetchAll(db, sql: Self.select + " WHERE items.id LIKE ? LIMIT 2", arguments: ["%\(reference)"])
        }
        guard let entry = matches.first else { throw ToddError(.notFound, "項目が見つかりません: \(reference)") }
        guard matches.count == 1 else { throw ToddError(.invalidInput, "複数の項目に一致します: \(reference)") }
        return entry
    }

    /// 同じURLの項目の件名
    public func title(of url: String) throws -> String? {
        try queue.read {
            try String.fetchOne($0, sql: "SELECT title FROM timeline_items WHERE url = ? ORDER BY occurredAt DESC LIMIT 1", arguments: [url])
        }
    }

    /// IssueやPRの題名。所有者とリポジトリの名前は、大文字と小文字を区別しない。
    private func gitHubTitle(of url: String) throws -> String? {
        try queue.read {
            try String.fetchOne($0, sql: "SELECT title FROM timeline_items WHERE url = ? COLLATE NOCASE ORDER BY occurredAt DESC LIMIT 1", arguments: [url])
        }
    }

    public func status(_ plugin: String) throws -> PluginStatus {
        try queue.read { try PluginStatus.fetchOne($0, key: plugin) } ?? PluginStatus(plugin: plugin)
    }

    private static let select = """
        SELECT items.*, IFNULL(marks.isFavorite, 0) AS isFavorite, marks.task
        FROM timeline_items items LEFT JOIN timeline_marks marks ON marks.item = items.id
        """

    // MARK: 印

    public func setFavorite(_ id: String, _ isFavorite: Bool) throws { try mark(id, "isFavorite", isFavorite) }
    public func setTask(_ id: String, _ task: String) throws { try mark(id, "task", task) }

    private func mark(_ id: String, _ column: String, _ value: any DatabaseValueConvertible) throws {
        try queue.write { try Self.mark(id, column, value, at: now(), $0) }
        ChangeNotification.post()
    }

    static func mark(_ id: String, _ column: String, _ value: any DatabaseValueConvertible, at date: Date, _ db: Database) throws {
        let changedAt = column == "task" ? "taskAt" : "favoriteAt"
        try db.execute(sql: """
            INSERT INTO timeline_marks (item, \(column), \(changedAt), updatedAt) VALUES (?, ?, ?, ?)
            ON CONFLICT (item) DO UPDATE SET \(column) = excluded.\(column), \(changedAt) = excluded.\(changedAt),
                updatedAt = MAX(updatedAt, excluded.updatedAt)
            """, arguments: [id, value, date, date])
    }

    /// タスクを作る元になった項目のID。古くなって削除された項目は含まない。
    public func sources(of task: String) throws -> [String] {
        try queue.read {
            try String.fetchAll($0, sql: """
                SELECT items.id FROM timeline_items items JOIN timeline_marks marks ON marks.item = items.id
                WHERE marks.task = ? ORDER BY items.occurredAt, items.id
                """, arguments: [task])
        }
    }

    /// 件名とリンクの入ったタスクをDraftに作り、項目に印を付ける。
    public func addTask(from entry: TimelineEntry, title: String? = nil, to tasks: TaskStore) throws -> TaskItem {
        var body = TaskBody.template
        if let source = entry.sourceTaskID {
            try body.appendToSection(.links, "- " + TaskBody.link(to: source, title: entry.title))
        }
        // 作成の通知に元のURLを含めるため、作成する前にLinksに入れる。
        if let url = entry.url, URL(string: url)?.scheme != nil {
            try body.appendToSection(.links, "- " + TaskBody.link(url: url, title: entry.title))
        }
        let item = try tasks.add(title: title ?? entry.title, body: body)
        try setTask(entry.id, item.id)
        return item
    }

    // MARK: 取得

    /// 取得の時刻が来ていれば取得する。取得したら `true` を返す。
    ///
    /// GUIとCLIが同時に呼んでも、同じプラグインは1つずつ動かす。失敗は記録して投げる。
    @discardableResult
    public func fetch(
        _ plugin: Plugin, _ configuration: PluginConfiguration?, environment: [String: String],
        force: Bool = false, timeout: TimeInterval = 60
    ) throws -> Bool {
        guard plugin.fetches else {
            if force { throw ToddError(.invalidInput, "\(plugin.name)は、タイムラインの取得をしないプラグインです") }
            return false
        }
        guard let claim = try AppClaim(locks.appending(path: "plugin-\(plugin.id).lock")) else {
            if force { throw ToddError(.failed, "\(plugin.name)は、ほかで取得中です") }
            return false
        }
        defer { withExtendedLifetime(claim) {} }
        guard try force || status(plugin.id).isDue(plugin, at: now()) else { return false }

        do {
            let settings = try plugin.settings(configuration)
            // 続きがある限り呼ぶ。終わらないプラグインに備えて、回数を限る。
            for _ in 0..<50 {
                let result = try PluginRunner.fetch(
                    plugin, settings: settings, cursor: try status(plugin.id).cursor, environment: environment, timeout: timeout
                )
                try save(result, plugin.id)
                ChangeNotification.post()
                if !result.hasMore { break }
            }
        } catch {
            try queue.write { db in
                var status = try PluginStatus.fetchOne(db, key: plugin.id) ?? PluginStatus(plugin: plugin.id)
                status.attemptedAt = now()
                status.failures += 1
                status.error = (error as? ToddError)?.message ?? "\(error)"
                try status.save(db)
            }
            ChangeNotification.post()
            throw error
        }
        return true
    }

    func save(_ result: FetchResult, _ plugin: String) throws {
        let now = now(), cutoff = now.addingTimeInterval(-Self.retention)
        try queue.write { db in
            for item in result.items where !item.externalId.isEmpty && item.occurredAt >= cutoff {
                let text = Self.clean(title: item.title, summary: item.summary ?? "", author: item.author, url: item.url)
                try db.execute(sql: """
                    INSERT INTO timeline_items (id, plugin, externalId, occurredAt, title, summary, author, url, updatedAt)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (plugin, externalId) DO UPDATE SET occurredAt = excluded.occurredAt, title = excluded.title,
                        summary = excluded.summary, author = excluded.author, url = excluded.url, updatedAt = excluded.updatedAt
                    """, arguments: [
                        UUIDv7.generate(), plugin, item.externalId, item.occurredAt, text.title, text.summary, text.author, text.url, now,
                    ])
            }
            for event in result.events.compactMap(\.cleaned) where event.occurredAt >= cutoff {
                try db.execute(sql: "INSERT OR REPLACE INTO plugin_events (id, plugin, subject, label, text, occurredAt, repository, branch) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", arguments: [
                    event.id, plugin, event.subject, event.label, event.text, event.occurredAt, event.repository, event.branch,
                ])
            }
            var status = try PluginStatus.fetchOne(db, key: plugin) ?? PluginStatus(plugin: plugin)
            (status.cursor, status.attemptedAt, status.fetchedAt, status.failures, status.error) = (result.cursor, now, now, 0, nil)
            try status.save(db)
            try Self.removeExpired(db, now)
        }
    }

    /// 取得した出来事を、関係するタスクのLogsに書く。`name` は、プラグインのIDから名前を求める。
    /// 登録したIssueとPRの題名が分かれば、Linksにも補う。1つのタスクに書けなくても、ほかのタスクには書く。
    public func recordEvents(in tasks: TaskStore, name: (String) -> String?) throws {
        let rows = try queue.read { try Row.fetchAll($0, sql: "SELECT * FROM plugin_events ORDER BY occurredAt") }
        let events = rows.map { row in
            (plugin: row["plugin"] as String, event: ExternalEvent(
                id: row["id"], subject: row["subject"], label: row["label"], text: row["text"], occurredAt: row["occurredAt"],
                repository: row["repository"], branch: row["branch"]
            ))
        }
        let subjects = Dictionary(grouping: events, by: \.event.subject).sorted { $0.key < $1.key }
        var failure: (any Error)?
        for item in try tasks.snapshot().allItems {
            for (subject, events) in subjects {
                let events = (plugin: events[0].plugin, list: events.map(\.event))
                guard item.github.contains(where: { GitHubLink.isSame($0, subject) }) || TaskStore.canRegister(events.list, to: item) else { continue }
                do {
                    try tasks.recordEvents(item.id, events.list, from: name(events.plugin) ?? events.plugin)
                } catch {
                    failure = failure ?? error
                }
            }
        }
        // 上で登録したものも含めるため、読み直す。
        for item in try tasks.snapshot().allItems where !item.github.isEmpty {
            do {
                try tasks.completeGitHubLinks(item.id, title: gitHubTitle)
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }

    /// 期限の過ぎた項目を消す。
    public func removeExpired() throws {
        try queue.write { try Self.removeExpired($0, now()) }
    }

    private static func removeExpired(_ db: Database, _ now: Date) throws {
        try db.execute(sql: """
            DELETE FROM timeline_items WHERE occurredAt < ?
                AND id NOT IN (SELECT item FROM timeline_marks WHERE isFavorite OR updatedAt >= ?)
            """, arguments: [now.addingTimeInterval(-retention), now.addingTimeInterval(-markRetention)])
        try db.execute(sql: "DELETE FROM plugin_events WHERE occurredAt < ?", arguments: [now.addingTimeInterval(-retention)])
        try db.execute(sql: "DELETE FROM timeline_marks WHERE item NOT IN (SELECT id FROM timeline_items)")
    }

    /// 外部から来た項目を、保存してよい形にする。
    static func clean(title: String, summary: String, author: String?, url: String?) -> (title: String, summary: String, author: String?, url: String?) {
        let title = singleLine(title, limit: 300)
        let url = url.flatMap(URL.init(string:)).flatMap { ExternalLink.isAllowed($0) ? $0.absoluteString : nil }
        return (title.isEmpty ? "(件名なし)" : title, plain(summary, limit: 2000), author.map { singleLine($0, limit: 200) }, url)
    }

    /// 外部から来た文字列なので、表示を乱す制御文字や見えない文字を取り除く。
    static func plain(_ text: String, limit: Int) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            // 絵文字をつなぐ文字だけは残す。
            case .format where scalar.value != 0x200D: continue
            case .control, .lineSeparator, .paragraphSeparator: result.append(scalar == "\n" ? "\n" : " ")
            default: if scalar.value != 0x034F { result.append(scalar) }
            }
        }
        return String(String(result).replacing(/[^\S\n]+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }

    static func singleLine(_ text: String, limit: Int) -> String { plain(text.replacing(/\s+/, with: " "), limit: limit) }
}
