import Foundation
import GRDB

extension LocalDate: DatabaseValueConvertible {}
extension WaitingState: DatabaseValueConvertible {}
extension TaskItem: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "tasks"
}

/// `tasks` フォルダのファイルのうち、タスクとして扱えなかったもの。
public struct FileProblem: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// クラウドストレージが作った競合コピー
        case conflict
        /// 形式の誤り
        case invalid
    }

    public let kind: Kind
    public let file: String
    public let taskId: String?
    public let message: String
}

/// Markdownから作る索引。失われても、ファイルから作り直せる。
final class TaskIndex: Sendable {
    /// テーブルの構成か読み取り方を変えたら増やす。古い索引は作り直される。
    static let version = 4

    private let queue: DatabaseQueue
    private let folder: URL

    init(file: URL, folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            queue = try Self.open(file)
        } catch let error as DatabaseError
            where [.SQLITE_NOTADB, .SQLITE_CORRUPT].contains(error.resultCode) {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: file.path + suffix)
            }
            queue = try Self.open(file)
        }
    }

    private static func open(_ file: URL) throws -> DatabaseQueue {
        var configuration = GRDB.Configuration()
        configuration.busyMode = .timeout(10)
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        try queue.writeWithoutTransaction { db in
            _ = try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")
            guard try currentVersion(db) != version else { return }
            try db.inTransaction(.immediate) {
                // 別のプロセスが先に作り終えているかもしれないので、ロックを取ってから確かめ直す。
                if try currentVersion(db) != version { try createSchema(db) }
                return .commit
            }
        }
        return queue
    }

    private static func currentVersion(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    }

    private static func createSchema(_ db: Database) throws {
        for table in ["tasks", "links", "files"] {
            try db.execute(sql: "DROP TABLE IF EXISTS \(table)")
        }
        try db.execute(sql: """
            CREATE TABLE tasks (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                type TEXT NOT NULL,
                parent TEXT,
                "group" TEXT,
                scheduledOn TEXT,
                "order" TEXT NOT NULL,
                waiting TEXT,
                workspaces TEXT NOT NULL,
                github TEXT NOT NULL,
                outputs TEXT NOT NULL,
                registeredAt DATETIME NOT NULL,
                doneAt DATETIME
            );
            CREATE TABLE links (
                source TEXT NOT NULL,
                target TEXT NOT NULL,
                PRIMARY KEY (source, target)
            ) WITHOUT ROWID;
            CREATE INDEX links_target ON links(target);
            CREATE TABLE files (
                name TEXT PRIMARY KEY NOT NULL,
                signature TEXT NOT NULL,
                taskId TEXT,
                problem TEXT,
                message TEXT
            ) WITHOUT ROWID;
            PRAGMA user_version = \(version);
            """)
    }

    /// 前回から変わったファイルだけを読み直す。
    func refresh() throws {
        let current = try signatures()
        let known = try queue.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT name, signature FROM files")
                .map { ($0["name"] as String, $0["signature"] as String) })
        }
        let changed = current.filter { known[$0.key] != $0.value }
        let removed = known.keys.filter { current[$0] == nil }
        if changed.isEmpty, removed.isEmpty { return }

        // 読んでいる間にファイルが変わっても、古い署名と組で記録されるので、次回に読み直される。
        let entries = try changed.compactMap { name, signature in
            try Files.readText(orInvalid: folder.appending(path: name)).map { (name, signature, Self.read(name, $0)) }
        }
        try queue.write { db in
            for name in removed { try Self.forget(name, db) }
            for (name, signature, content) in entries {
                try Self.forget(name, db)
                try Self.record(name, signature, content, db)
            }
        }
    }

    func rebuild() throws {
        try queue.write { db in try Self.createSchema(db) }
        try refresh()
    }

    func allTasks() throws -> [TaskItem] {
        try queue.read { try TaskItem.fetchAll($0) }
    }

    func problems() throws -> [FileProblem] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM files WHERE problem IS NOT NULL ORDER BY name").map {
                FileProblem(kind: .init(rawValue: $0["problem"])!, file: $0["name"], taskId: $0["taskId"], message: $0["message"])
            }
        }
    }

    /// 本文で `id` にリンクしているタスクのID
    func backlinks(to id: String) throws -> [String] {
        try queue.read { try String.fetchAll($0, sql: "SELECT source FROM links WHERE target = ? ORDER BY source", arguments: [id]) }
    }

    private enum Content {
        case task(TaskItem, links: Set<String>)
        case problem(FileProblem.Kind, taskId: String?, message: String)
    }

    private static func read(_ name: String, _ text: Files.Text) -> Content {
        let expected = String(name.dropLast(3))
        guard case .valid(let text) = text else {
            return .problem(.invalid, taskId: nil, message: "UTF-8として読み取れません")
        }
        do {
            let file = try TaskFile(parsing: text)
            if file.item.id == expected { return .task(file.item, links: file.body.linkedTaskIDs) }
            if UUIDv7.isValid(expected) {
                return .problem(.invalid, taskId: nil, message: "ファイル名とfrontmatterの id が異なります")
            }
            return .problem(.conflict, taskId: file.item.id, message: "同じタスクの競合コピーです")
        } catch {
            return .problem(.invalid, taskId: nil, message: "\(error)")
        }
    }

    private static func forget(_ name: String, _ db: Database) throws {
        let problem = try Row.fetchOne(db, sql: "SELECT taskId, problem FROM files WHERE name = ?", arguments: [name])
        if let problem, let id = problem["taskId"] as String?, problem["problem"] as String? == nil {
            try db.execute(sql: "DELETE FROM tasks WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM links WHERE source = ?", arguments: [id])
        }
        try db.execute(sql: "DELETE FROM files WHERE name = ?", arguments: [name])
    }

    private static func record(_ name: String, _ signature: String, _ content: Content, _ db: Database) throws {
        let insert = "INSERT INTO files (name, signature, taskId, problem, message) VALUES (?, ?, ?, ?, ?)"
        switch content {
        case .task(let item, let links):
            try item.insert(db)
            for target in links {
                try db.execute(sql: "INSERT INTO links VALUES (?, ?)", arguments: [item.id, target])
            }
            try db.execute(sql: insert, arguments: [name, signature, item.id, nil, nil])
        case .problem(let kind, let taskId, let message):
            try db.execute(sql: insert, arguments: [name, signature, taskId, kind.rawValue, message])
        }
    }

    /// ファイル名と、内容が変わったかを判断するための値
    private func signatures() throws -> [String: String] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        var result: [String: String] = [:]
        for name in names where name.hasSuffix(".md") && !name.hasPrefix(".") {
            var info = stat()
            guard stat(folder.path + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            result[name] = "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }
        return result
    }
}

extension Files {
    enum Text {
        case valid(String)
        case invalidEncoding
    }

    static func readText(orInvalid url: URL) throws -> Text? {
        try readIfExists(url).map { String(data: $0, encoding: .utf8).map(Text.valid) ?? .invalidEncoding }
    }
}
