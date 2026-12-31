import Foundation
import GRDB
import Testing
@testable import ToddCore

@Suite struct SyncTests {
    /// 同期フォルダを共有する、1台のMac
    struct Mac {
        let paths: ToddPaths
        let timeline: TimelineStore
        let sync: StateSync
        let clock: Clock

        init(_ root: URL, _ name: String) throws {
            paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: name))
            let clock = Clock()
            self.clock = clock
            timeline = try TimelineStore(paths: paths, now: { clock.now })
            sync = try StateSync(paths: paths, host: name, name: name, now: { clock.now })
        }

        func save(_ id: String, _ title: String = "件名", age: TimeInterval = 0) throws {
            let item = FetchedItem(externalId: id, occurredAt: clock.now.addingTimeInterval(-age), title: title, summary: "", author: nil, url: "https://example.com/\(id)")
            try timeline.save(FetchResult(items: [item], cursor: nil, hasMore: false), "sample")
        }
        func entry(_ id: String) throws -> TimelineEntry? { try timeline.entries().first { $0.externalId == id } }
        func replica() throws -> URL {
            paths.dataRoot.appending(path: "sync/\(try #require(sync.replicas().first { $0.isThisMac }).machine).sqlite")
        }
    }

    final class Clock: @unchecked Sendable {
        var now = Date()
        func advance(_ seconds: TimeInterval = 60) { now += seconds }
    }

    let root = URL.temporaryDirectory.appending(path: "todd-sync-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let a: Mac, b: Mac

    init() throws { (a, b) = (try Mac(root, "a"), try Mac(root, "b")) }

    private func advance(_ seconds: TimeInterval = 60) { for mac in [a, b] { mac.clock.advance(seconds) } }

    /// 双方の変更が行き渡るまで同期する。
    private func settle() throws { for mac in [a, b, a, b] { try mac.sync.run() } }

    @Test func sameLogOnTwoMacs() throws {
        let tasks = try TaskStore(paths: a.paths, timeZone: .gmt)
        try tasks.add(title: "共有")
        let snapshot = try tasks.snapshot()
        let other = try TaskStore(paths: b.paths, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        try a.timeline.importLogs(from: tasks, snapshot: snapshot, excluding: [])
        advance()
        try b.timeline.importLogs(from: other, snapshot: snapshot, excluding: [])
        try settle()
        let entries = try a.timeline.entries(snapshot: snapshot)
        #expect(entries.count == 1)
        #expect(try b.timeline.entries(snapshot: snapshot) == entries)
        #expect(try !a.timeline.importLogs(from: tasks, snapshot: snapshot, excluding: []))
    }

    @Test func sharesItemsAndMarksUnderOneID() throws {
        try a.save("both", "古い件名")
        advance()
        try b.save("both", "新しい件名")
        try b.save("only")
        let task = UUIDv7.generate(), before = [try a.entry("both")?.id, try b.entry("both")?.id]
        try a.timeline.setFavorite(try #require(before[0]), true)
        advance()
        // 別々の項目への操作は、どちらも残す。
        try b.timeline.setTask(try #require(before[1]), task)
        try settle()
        let entries = [try a.timeline.entries(), try b.timeline.entries()]
        #expect(entries[0] == entries[1] && entries[0].count == 2)
        let both = try #require(try a.entry("both"))
        #expect(both.title == "新しい件名" && both.isFavorite && both.task == task && both.id == before.compactMap(\.self).min())
        // 変わらなければ、書き出しも取り込みもしない。
        #expect(try !a.sync.export() && !b.sync.export() && !a.sync.importReplicas() && !b.sync.importReplicas())
    }

    @Test func removedFavoritesDoNotComeBack() throws {
        try a.save("old", age: 20 * 24 * 3600)
        let id = try #require(try a.entry("old")?.id)
        try a.timeline.setFavorite(id, true)
        try settle()
        #expect(try b.entry("old")?.isFavorite == true)
        advance(15 * 24 * 3600)
        try b.timeline.setFavorite(id, false)
        // 外した直後は、間違いに気付けるように残す。
        #expect(try b.entry("old") != nil)
        advance(2 * 24 * 3600)
        try b.timeline.removeExpired()
        #expect(try b.entry("old") == nil)
        try settle()
        #expect(try a.entry("old") == nil && b.entry("old") == nil)
    }

    @Test func leavesOutRecordsOfThisMac() throws {
        let chats = try ChatStore(paths: a.paths)
        try chats.startDraft("task", agent: .claude, request: "ひみつの依頼")
        try a.save("x")
        try a.sync.run()
        let data = try Data(contentsOf: a.replica())
        #expect(data.range(of: Data("ひみつの依頼".utf8)) == nil && data.range(of: Data("chat_tabs".utf8)) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: a.paths.dataRoot.appending(path: "sync").path).count == 1)
        #expect(try chats.tabs().count == 1)
    }

    @Test func reportsBrokenReplicasAndRecovers() throws {
        try a.save("x")
        try a.sync.run()
        let file = try a.replica(), good = try Data(contentsOf: file)
        try good.prefix(good.count / 2).write(to: file)
        try b.sync.run()
        #expect(try b.timeline.entries().isEmpty)
        #expect(try b.sync.replicas().first { !$0.isThisMac }?.error != nil)
        try good.write(to: file)
        try b.sync.run()
        #expect(try b.entry("x") != nil && b.sync.replicas().allSatisfy { $0.error == nil })
        // 競合コピーと、別の用途のファイルは読まない。
        let folder = file.deletingLastPathComponent()
        try good.write(to: folder.appending(path: "copy (1).sqlite"))
        try b.sync.run()
        #expect(try b.sync.replicas().count == 2)
    }

    /// 同期フォルダにはAIや別の端末からも書き込めるので、中身を信用しない。
    @Test func treatsReplicasAsOutsideData() throws {
        try a.save("evil")
        try a.save("typed")
        try a.sync.run()
        let queue = try DatabaseQueue(path: a.replica().path)
        try queue.write { db in
            try db.execute(sql: "UPDATE timeline_items SET title = ?, url = 'file:///etc/passwd', updatedAt = '2999-01-01 00:00:00.000' WHERE externalId = 'evil'", arguments: ["a\u{1B}[31m\u{202E}b\nc"])
            try db.execute(sql: "UPDATE timeline_items SET occurredAt = x'00ff' WHERE externalId = 'typed'")
        }
        try queue.close()
        try b.sync.run()
        let entry = try #require(try b.entry("evil"))
        #expect(entry.title == "a [31mb c" && entry.url == nil)
        #expect(try b.entry("typed") == nil)
        // 先の時刻が書かれていても、あとの変更が勝つ。
        advance()
        try b.save("evil", "正しい件名")
        try b.sync.run()
        #expect(try b.entry("evil")?.title == "正しい件名")

        let newer = try DatabaseQueue(path: a.replica().path)
        try newer.write { try $0.execute(sql: "PRAGMA user_version = 99") }
        try newer.close()
        try b.sync.run()
        #expect(try b.sync.replicas().first { !$0.isThisMac }?.error?.contains("新しい版") == true)
    }

    @Test func restoresFromItsOwnReplica() throws {
        try a.save("x")
        try a.sync.run()
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: a.paths.state.path + suffix) }
        let again = try Mac(root, "a")
        try again.sync.run()
        #expect(try again.entry("x") != nil)
    }

    @Test func copiedMacsGetTheirOwnID() throws {
        let file = LocalStateFile(localRoot: a.paths.localRoot)
        let first = try file.machine(host: "a")
        #expect(try file.machine(host: "a") == first && file.machine(host: "copied") != first)
        try file.update { $0.machineId = "../../../evil" }
        #expect(UUID(uuidString: try file.machine(host: "copied")) != nil)
    }
}
