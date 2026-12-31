import CryptoKit
import Foundation
import GRDB

/// `state.sqlite` の記録を、同期フォルダに置いた複製を通してほかのMacと合わせる。
///
/// 使用中のDBを同期フォルダに置くと壊れるおそれがあるので、Macごとに別の名前の複製を書き出し、互いに読む。
/// 複製はほかの端末やAIからも書き換えられるので、読むときは外部から来たデータとして確かめる。
public final class StateSync: Sendable {
    /// 複製を書き出したMacと、最後に読み書きした結果。
    public struct Replica: Codable, Equatable, Sendable, Identifiable, FetchableRecord {
        public let machine: String
        public let name: String?
        /// そのMacが書き出した時刻
        public let exportedAt: Date?
        /// このMacが最後に読み書きした時刻
        public let syncedAt: Date
        /// 読めなかった理由。読めていれば `nil`。
        public let error: String?
        public var isThisMac: Bool
        public var id: String { machine }
    }

    /// 複製の形式の版。読めない形に変えるときに上げる。
    static let format = 1
    private static let sizeLimit = 200_000_000

    private let paths: ToddPaths
    private let queue: DatabaseQueue
    private let host: String
    private let name: String
    private let now: @Sendable () -> Date
    private var folder: URL { paths.dataRoot.appending(path: "sync", directoryHint: .isDirectory) }

    public convenience init(paths: ToddPaths) throws {
        try self.init(paths: paths, host: Self.hardware, name: Host.current().localizedName ?? "Mac")
    }

    init(paths: ToddPaths, host: String, name: String, now: @escaping @Sendable () -> Date = { Date() }) throws {
        (self.paths, self.host, self.name, self.now) = (paths, host, name, now)
        queue = try StateDatabase.open(paths.state)
    }

    private static var hardware: String {
        var id = UUID().uuid, wait = timespec(tv_sec: 1, tv_nsec: 0)
        let result = withUnsafeMutablePointer(to: &id) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: 16) { gethostuuid($0, &wait) }
        }
        return result == 0 ? UUID(uuid: id).uuidString : ""
    }

    /// ほかのMacの変更を取り込んでから、このMacの変更を書き出す。
    public func run() throws {
        try importReplicas()
        try export()
    }

    public func replicas() throws -> [Replica] {
        let mine = try machine()
        return try queue.read { db in
            try Replica.fetchAll(db, sql: "SELECT *, machine = ? AS isThisMac FROM sync_state ORDER BY isThisMac DESC, name, machine", arguments: [mine])
        }
    }

    private func machine() throws -> String { try LocalStateFile(localRoot: paths.localRoot).machine(host: host) }

    private func locked<Result>(_ body: () throws -> Result) throws -> Result {
        try FileLock.withLock(at: paths.locks.appending(path: "sync.lock"), body)
    }

    private func withTemporaryFile<Result>(_ body: (URL) throws -> Result) throws -> Result {
        let file = paths.temporary.appending(path: "sync-\(UUIDv7.generate()).sqlite")
        try FileManager.default.createDirectory(at: paths.temporary, withIntermediateDirectories: true)
        defer { for suffix in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) } }
        return try body(file)
    }

    // MARK: 書き出し

    /// 前に書き出したときから変わっていれば、複製を置き換える。置き換えたら `true` を返す。
    @discardableResult
    public func export() throws -> Bool {
        try locked {
            let machine = try machine(), file = folder.appending(path: "\(machine).sqlite")
            let (last, current) = try queue.read { db in
                (try String.fetchOne(db, sql: "SELECT fingerprint FROM sync_state WHERE machine = ?", arguments: [machine]), try Self.fingerprint(db))
            }
            guard last != current || !FileManager.default.fileExists(atPath: file.path) else { return false }
            let exportedAt = now()
            let fingerprint = try withTemporaryFile { draft in
                try queue.writeWithoutTransaction { try $0.execute(sql: "VACUUM INTO ?", arguments: [draft.path]) }
                let fingerprint = try prepare(draft, machine, exportedAt)
                try Files.write(Data(contentsOf: draft), to: file, temporary: paths.temporary)
                return fingerprint
            }
            try record(machine, fingerprint: fingerprint, name: name, exportedAt: exportedAt, error: nil)
            return true
        }
    }

    /// 複製から、このMacだけの記録を取り除く。チャットの依頼文などは、ほかのMacには要らない。
    private func prepare(_ file: URL, _ machine: String, _ exportedAt: Date) throws -> String {
        let copy = try DatabaseQueue(path: file.path)
        defer { try? copy.close() }
        return try copy.writeWithoutTransaction { db in
            _ = try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE")
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                    AND name NOT IN ('timeline_items', 'timeline_marks')
                """)
            for table in tables { try db.execute(sql: "DROP TABLE \(table.quotedDatabaseIdentifier)") }
            try db.execute(sql: "CREATE TABLE replica (name TEXT NOT NULL, exportedAt DATETIME NOT NULL)")
            try db.execute(sql: "INSERT INTO replica VALUES (?, ?)", arguments: [name, exportedAt])
            try db.execute(sql: "PRAGMA user_version = \(Self.format)")
            try db.execute(sql: "VACUUM")
            return try Self.fingerprint(db)
        }
    }

    private static func fingerprint(_ db: Database) throws -> String {
        var hash = SHA256()
        for sql in ["SELECT * FROM timeline_items ORDER BY id", "SELECT * FROM timeline_marks ORDER BY item"] {
            let rows = try Row.fetchCursor(db, sql: sql)
            while let row = try rows.next() {
                for value in row.databaseValues {
                    // 値の境目が分かるように、長さも含める。
                    let text = value.description
                    hash.update(data: Data("\(text.utf8.count):\(text)".utf8))
                }
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func record(_ machine: String, fingerprint: String, name: String?, exportedAt: Date?, error: String?) throws {
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO sync_state (machine, fingerprint, name, exportedAt, syncedAt, error) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT (machine) DO UPDATE SET fingerprint = excluded.fingerprint, name = IFNULL(excluded.name, name),
                    exportedAt = IFNULL(excluded.exportedAt, exportedAt), syncedAt = excluded.syncedAt, error = excluded.error
                """, arguments: [machine, fingerprint, name, exportedAt, now(), error])
        }
    }

    // MARK: 取り込み

    private struct Item {
        let id: String, plugin: String, externalId: String, occurredAt: Date
        let title: String, summary: String, author: String?, url: String?, updatedAt: Date
        let isFavorite: Bool, favoriteAt: Date?, task: String?, taskAt: Date?
    }

    /// 前に読んだときから変わった複製を取り込む。このMacの記録が変わったら `true` を返す。
    @discardableResult
    public func importReplicas() throws -> Bool {
        let changed = try locked {
            let machine = try machine()
            let known = try queue.read { db in
                try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT machine, fingerprint FROM sync_state")
                    .map { ($0["machine"] as String, $0["fingerprint"] as String) })
            }
            var changed = false
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files.sorted(by: { $0.path < $1.path }) where file.pathExtension == "sqlite" {
                let other = file.deletingPathExtension().lastPathComponent
                // クラウドが作った競合コピーなど、名前の違うファイルは読まない。
                guard Self.isID(other) else { continue }
                // 自分の複製は、このMacのDBが失われたときだけ読む。
                if other == machine, known[machine] != nil { continue }
                let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let fingerprint = "\(values.fileSize ?? 0)-\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
                guard known[other] != fingerprint else { continue }
                // 届いている途中のファイルかもしれないので、失敗したら、次に変わるまで待つ。
                do {
                    let (name, exportedAt, items) = try read(file, size: values.fileSize ?? 0)
                    if try merge(items) { changed = true }
                    if other != machine { try record(other, fingerprint: fingerprint, name: name, exportedAt: exportedAt, error: nil) }
                } catch {
                    let message = (error as? ToddError)?.message ?? "\(error)"
                    if other != machine { try record(other, fingerprint: fingerprint, name: nil, exportedAt: nil, error: message) }
                }
            }
            return changed
        }
        if changed { ChangeNotification.post() }
        return changed
    }

    private static func isID(_ text: String) -> Bool { text.wholeMatch(of: /[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/) != nil }

    private func read(_ file: URL, size: Int) throws -> (name: String?, exportedAt: Date?, items: [Item]) {
        guard size <= Self.sizeLimit else { throw ToddError(.failed, "複製が大きすぎます") }
        return try withTemporaryFile { copy in
            // 読んでいる途中で置き換えられないように、手元に写す。
            try Data(contentsOf: file).write(to: copy)
            var configuration = GRDB.Configuration()
            configuration.readonly = true
            configuration.prepareDatabase { try $0.execute(sql: "PRAGMA trusted_schema = OFF; PRAGMA cell_size_check = ON") }
            let replica = try DatabaseQueue(path: copy.path, configuration: configuration)
            defer { try? replica.close() }
            return try replica.read { db in
                guard try String.fetchOne(db, sql: "PRAGMA quick_check(1)") == "ok" else { throw ToddError(.failed, "複製が壊れています") }
                let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                guard version <= Self.format else { throw ToddError(.failed, "新しい版のTODDが書き出した複製です。このMacのTODDを更新してください") }
                let tables = try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
                guard version > 0, tables.isSuperset(of: ["timeline_items", "timeline_marks", "replica"]) else {
                    throw ToddError(.failed, "TODDが書き出した複製ではありません")
                }
                let info = try Row.fetchOne(db, sql: "SELECT * FROM replica")
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT items.*, marks.isFavorite, marks.favoriteAt, marks.task, marks.taskAt
                    FROM timeline_items items LEFT JOIN timeline_marks marks ON marks.item = items.id LIMIT 100000
                    """)
                var items: [Item] = []
                while let row = try rows.next() { if let item = item(row) { items.append(item) } }
                let name: String? = info.flatMap { Self.value($0, "name") }
                return (name.map { TimelineStore.singleLine($0, limit: 60) }, info.flatMap { date($0, "exportedAt") }, items)
            }
        }
    }

    /// 型の違う値で止まらないように、読めなければ `nil` にする。
    private static func value<Value: DatabaseValueConvertible>(_ row: Row, _ column: String) -> Value? {
        (row[column] as DatabaseValue?).flatMap { Value.fromDatabaseValue($0) }
    }

    /// 先の時刻が書かれていると、あとの変更がずっと負けてしまうので、いまの時刻までにする。
    private func date(_ row: Row, _ column: String) -> Date? { Self.value(row, column).map { min($0, now()) } }

    private func item(_ row: Row) -> Item? {
        guard let id: String = Self.value(row, "id"), Self.isID(id),
              let plugin: String = Self.value(row, "plugin"), plugin.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,63}/) != nil,
              let externalId: String = Self.value(row, "externalId"), !externalId.isEmpty, externalId.utf8.count <= 1000,
              let occurredAt: Date = Self.value(row, "occurredAt"), let updatedAt = date(row, "updatedAt"),
              let title: String = Self.value(row, "title"), let summary: String = Self.value(row, "summary") else { return nil }
        let text = TimelineStore.clean(title: title, summary: summary, author: Self.value(row, "author"), url: Self.value(row, "url"))
        let task: String? = Self.value(row, "task")
        return Item(
            id: id, plugin: plugin, externalId: externalId, occurredAt: occurredAt,
            title: text.title, summary: text.summary, author: text.author, url: text.url, updatedAt: updatedAt,
            isFavorite: Self.value(row, "isFavorite") ?? false, favoriteAt: date(row, "favoriteAt"),
            task: task.flatMap { Self.isID($0) ? $0 : nil }, taskAt: date(row, "taskAt")
        )
    }

    /// 項目ごとに新しい方を残す。オーナーの操作は、お気に入りとタスクを別々に比べる。
    private func merge(_ items: [Item]) throws -> Bool {
        let cutoff = now().addingTimeInterval(-TimelineStore.retention)
        return try queue.write { db in
            let before = db.totalChangesCount
            for item in items { try merge(item, cutoff, db) }
            return db.totalChangesCount != before
        }
    }

    private func merge(_ item: Item, _ cutoff: Date, _ db: Database) throws {
        func exists(_ id: String) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM timeline_items WHERE id = ?)", arguments: [id]) ?? false
        }
        let content: StatementArguments = [item.occurredAt, item.title, item.summary, item.author, item.url, item.updatedAt]
        let local = try Row.fetchOne(
            db, sql: "SELECT id, updatedAt FROM timeline_items WHERE plugin = ? AND externalId = ?", arguments: [item.plugin, item.externalId]
        )
        var id = item.id
        if let local {
            id = local["id"]
            // 2台が同じメールを取得すると、IDの違う項目ができる。どのMacでも同じ結果になるように、小さい方にそろえる。
            if item.id < id, try !exists(item.id) {
                try db.execute(sql: "DELETE FROM timeline_marks WHERE item = ?", arguments: [item.id])
                try db.execute(sql: "UPDATE timeline_items SET id = ? WHERE id = ?", arguments: [item.id, id])
                try db.execute(sql: "UPDATE timeline_marks SET item = ? WHERE item = ?", arguments: [item.id, id])
                id = item.id
            }
            if item.updatedAt > local["updatedAt"] {
                try db.execute(sql: """
                    UPDATE timeline_items SET occurredAt = ?, title = ?, summary = ?, author = ?, url = ?, updatedAt = ? WHERE id = ?
                    """, arguments: content + [id])
            }
        } else {
            guard item.occurredAt >= cutoff || item.isFavorite else { return }
            if try exists(id) { id = UUIDv7.generate() }
            try db.execute(sql: """
                INSERT INTO timeline_items (occurredAt, title, summary, author, url, updatedAt, id, plugin, externalId)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: content + [id, item.plugin, item.externalId])
        }
        let mark = try Row.fetchOne(db, sql: "SELECT favoriteAt, taskAt FROM timeline_marks WHERE item = ?", arguments: [id])
        if let favoriteAt = item.favoriteAt, favoriteAt > mark?["favoriteAt"] ?? .distantPast {
            try TimelineStore.mark(id, "isFavorite", item.isFavorite, at: favoriteAt, db)
        }
        if let task = item.task, let taskAt = item.taskAt, taskAt > mark?["taskAt"] ?? .distantPast {
            try TimelineStore.mark(id, "task", task, at: taskAt, db)
        }
    }
}
