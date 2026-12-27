import Foundation
import Synchronization
import Testing
@testable import ToddCore

final class Clock: Sendable {
    private let value: Mutex<Date>
    init(_ time: String) { value = Mutex(Timestamp.parse(time)!) }
    var now: Date { value.withLock { $0 } }
    func set(_ time: String) { value.withLock { $0 = Timestamp.parse(time)! } }
}

/// テストごとに独立した保存先を作り、終わったら消す。
final class Fixture {
    let root: URL
    let paths: ToddPaths
    let clock = Clock("2026-12-12T10:00:00+09:00")
    let store: TaskStore

    init() throws {
        root = URL.temporaryDirectory.appending(path: "todd-tests-\(UUIDv7.generate())", directoryHint: .isDirectory)
        paths = ToddPaths(
            dataRoot: root.appending(path: "data", directoryHint: .isDirectory),
            localRoot: root.appending(path: "local", directoryHint: .isDirectory)
        )
        store = try Self.makeStore(paths, clock)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    static func makeStore(_ paths: ToddPaths, _ clock: Clock) throws -> TaskStore {
        try TaskStore(paths: paths, timeZone: TimeZone(identifier: "Asia/Tokyo")!, now: { clock.now })
    }

    func titles(_ group: GroupID) throws -> [String] {
        try store.snapshot().openTasks(in: group).map(\.title)
    }

    func text(_ id: String) throws -> String {
        try String(contentsOf: paths.taskFile(id), encoding: .utf8)
    }
}

@Suite struct TaskStoreTests {
    let fixture: Fixture
    var store: TaskStore { fixture.store }

    init() throws { fixture = try Fixture() }

    @Test func newTasksGoToTheEndOfDraft() throws {
        let first = try store.add(title: " 1つ目 ")
        try store.add(title: "2つ目")
        #expect(try fixture.titles(.builtIn(.draft)) == ["1つ目", "2つ目"])
        #expect(UUIDv7.isValid(first.id))
        #expect(try store.body(of: first.id) == .template)
    }

    @Test func rejectsEmptyTitle() {
        #expect(throws: ToddError.self) { try store.add(title: " \n") }
    }

    @Test func unfinishedTasksCarryOverWithoutRewritingFiles() throws {
        let today = try store.add(title: "今日", to: .group(.builtIn(.today)))
        try store.add(title: "明日", to: .group(.builtIn(.tomorrow)))
        let before = try fixture.text(today.id)

        fixture.clock.set("2026-12-13T03:00:00+09:00")
        #expect(try fixture.titles(.builtIn(.today)) == ["今日"])
        #expect(try fixture.titles(.builtIn(.tomorrow)) == ["明日"])

        fixture.clock.set("2026-12-20T09:00:00+09:00")
        #expect(Set(try fixture.titles(.builtIn(.today))) == ["今日", "明日"])
        #expect(try fixture.titles(.builtIn(.tomorrow)).isEmpty)
        #expect(try fixture.text(today.id) == before)
    }

    @Test func movesBetweenGroupsAndReorders() throws {
        let a = try store.add(title: "a"), b = try store.add(title: "b"), c = try store.add(title: "c")
        try store.move(c.id, at: .before(a.id))
        #expect(try fixture.titles(.builtIn(.draft)) == ["c", "a", "b"])
        try store.move(c.id, at: .after(a.id))
        #expect(try fixture.titles(.builtIn(.draft)) == ["a", "c", "b"])

        let moved = try store.move(b.id, to: .group(.builtIn(.tomorrow)))
        #expect(moved.scheduledOn == LocalDate("2026-12-13"))
        let returned = try store.move(b.id, to: .group(.builtIn(.later)))
        #expect(returned.scheduledOn == nil)
        #expect(throws: ToddError.self) { try store.move(a.id, at: .before(b.id)) }
        #expect(throws: ToddError.self) { try store.move(a.id, to: .group(.builtIn(.done))) }
    }

    /// 2台のMacで同時に追加すると、同じ並び順の値ができる。その間にも移せることを確かめる。
    @Test func renumbersWhenOrdersCollide() throws {
        let ids = try ["a", "b", "c", "d"].enumerated().map { number, title in
            // 値が同じときはIDの順になるので、作成した時刻をずらして順を固定する。
            fixture.clock.set("2026-12-12T10:00:0\(number)+09:00")
            return try store.add(title: title).id
        }
        for id in ids.prefix(3) {
            let text = try fixture.text(id).replacing(/order: .*/, with: "order: a5")
            try text.write(to: fixture.paths.taskFile(id), atomically: true, encoding: .utf8)
        }
        let sorted = try store.snapshot().openTasks(in: .builtIn(.draft)).map(\.id)
        #expect(sorted == [ids[3]] + ids.prefix(3))
        try store.move(ids[3], at: .after(ids[0]))
        #expect(try fixture.titles(.builtIn(.draft)) == ["a", "d", "b", "c"])
    }

    @Test func subtasksFollowTheirParent() throws {
        let parent = try store.add(title: "親", to: .group(.builtIn(.today)))
        let child = try store.add(title: "子", to: .parent(parent.id))
        let snapshot = try store.snapshot()
        #expect(snapshot.group(of: child) == .builtIn(.today))
        #expect(child.group == nil)
        #expect(throws: ToddError.self) { try store.add(title: "孫", to: .parent(child.id)) }
        let other = try store.add(title: "別")
        #expect(throws: ToddError.self) { try store.move(parent.id, to: .parent(other.id)) }
        #expect(throws: ToddError.self) { try store.move(other.id, to: .parent(other.id)) }

        let promoted = try store.move(child.id, to: .group(.builtIn(.later)))
        #expect(promoted.parent == nil)
        #expect(try store.snapshot().subtasks(of: parent.id).isEmpty)
    }

    @Test func completionRules() throws {
        let parent = try store.add(title: "親", to: .group(.builtIn(.later)))
        let one = try store.add(title: "1", to: .parent(parent.id))
        let two = try store.add(title: "2", to: .parent(parent.id))
        try store.setWaiting(two.id, .ai)
        try store.complete(one.id)
        #expect(try store.snapshot().group(of: one) == .builtIn(.later))

        let error = #expect(throws: ToddError.self) { try store.complete(parent.id) }
        #expect(error?.code == .confirmationRequired)
        #expect(try store.snapshot()[parent.id]?.isDone == false)

        fixture.clock.set("2026-12-13T02:00:00+09:00")
        try store.complete(parent.id, includingSubtasks: true)
        let snapshot = try store.snapshot()
        #expect(snapshot[two.id]?.isDone == true)
        #expect(snapshot[two.id]?.waiting == nil)
        let days = snapshot.tree()[0].days
        #expect(days.map(\.date.description) == ["2026-12-12"])
        #expect(days[0].tasks[0].subtasks.count == 2)

        #expect(throws: ToddError.self) { try store.reopen(two.id) }
        #expect(throws: ToddError.self) { try store.setWaiting(parent.id, .owner) }
        #expect(throws: ToddError.self) { try store.add(title: "3", to: .parent(parent.id)) }
        try store.reopen(parent.id)
        #expect(try fixture.titles(.builtIn(.later)) == ["親"])
    }

    @Test func deletingAndRestoring() throws {
        let parent = try store.add(title: "親")
        let early = try store.add(title: "先に削除", to: .parent(parent.id))
        let child = try store.add(title: "子", to: .parent(parent.id))
        try store.delete(early.id)
        fixture.clock.set("2026-12-12T11:00:00+09:00")
        try store.delete(parent.id)
        #expect(try store.snapshot().allItems.isEmpty)
        #expect(throws: ToddError.self) { try store.restore(child.id) }

        try store.restore(String(parent.id.suffix(12)))
        #expect(try store.snapshot().subtasks(of: parent.id).map(\.title) == ["子"])
        #expect(try store.deletedTasks().map(\.id) == [early.id])
        #expect(try !fixture.text(parent.id).contains("deletedAt"))
        #expect(try store.restore(early.id).parent == parent.id)
    }

    @Test func sectionsLinksAndBacklinks() throws {
        let target = try store.add(title: "対象")
        let source = try store.add(title: "元")
        try store.setSection(source.id, .background, to: "[[\(target.id)|対象]] の続き")
        #expect(try store.backlinks(to: target.id) == [source.id])

        try store.addLink(source.id, url: "https://example.com/a_(b)", title: "資料[1]\n続き")
        try store.addLink(source.id, url: "https://example.com/a_(b)")
        #expect(try store.body(of: source.id).section(.links) == "- [資料\\[1\\] 続き](https://example.com/a_%28b%29)")
        #expect(throws: ToddError.self) { try store.addLink(source.id, url: "例") }
    }

    @Test func groupsAreConfigurable() throws {
        let group = try store.addGroup(name: "今週")
        #expect(throws: ToddError.self) { try store.addGroup(name: "TODAY") }
        let open = try store.add(title: "未完了", to: .group(group.id))
        let done = try store.add(title: "完了", to: .group(group.id))
        try store.complete(done.id)
        try store.renameGroup(group.id, to: "今月")
        try store.moveGroup(group.id, before: .builtIn(.draft))
        #expect(try store.configuration().groups.map(\.name) == ["Done", "今月", "Draft", "Today", "Tomorrow", "Later"])

        try store.deleteGroup(group.id)
        #expect(try fixture.titles(.builtIn(.later)) == ["未完了"])
        #expect(try store.reopen(done.id).group == "later")
        #expect(try store.snapshot().group(of: open) == .builtIn(.later))
        #expect(throws: ToddError.self) { try store.deleteGroup(.builtIn(.draft)) }
    }

    @Test func configurationKeepsUnknownKeys() throws {
        try FileManager.default.createDirectory(at: fixture.paths.dataRoot, withIntermediateDirectories: true)
        try "appearance:\n  theme: dark\n".write(to: fixture.paths.config, atomically: true, encoding: .utf8)
        try store.updateConfiguration { $0.dayStartHour = 5 }
        let text = try String(contentsOf: fixture.paths.config, encoding: .utf8)
        #expect(text == "appearance:\n  theme: dark\ndayStartHour: 5\n")
        #expect(throws: ToddError.self) { try store.updateConfiguration { $0.dayStartHour = 24 } }
    }

    @Test func brokenConfigurationIsNotOverwritten() throws {
        try FileManager.default.createDirectory(at: fixture.paths.dataRoot, withIntermediateDirectories: true)
        try "groups: [".write(to: fixture.paths.config, atomically: true, encoding: .utf8)
        #expect(throws: ToddError.self) { try store.addGroup(name: "x") }
        #expect(try String(contentsOf: fixture.paths.config, encoding: .utf8) == "groups: [")
    }

    @Test func dailyNotes() throws {
        let date = LocalDate("2026-12-12")!
        #expect(try store.dailyNote(date) == "")
        try store.setDailyNote(date, to: "朝")
        try store.setDailyNote(date, to: "夕\n", append: true)
        #expect(try store.dailyNote(date) == "朝\n夕\n")
    }
}

@Suite struct ExternalChangeTests {
    let fixture: Fixture
    var store: TaskStore { fixture.store }

    init() throws { fixture = try Fixture() }

    @Test func reflectsEditsAndDeletionsMadeOutside() throws {
        let item = try store.add(title: "元の題")
        let url = fixture.paths.taskFile(item.id)
        try fixture.text(item.id).replacing("元の題", with: "新しい題").write(to: url, atomically: true, encoding: .utf8)
        #expect(try store.snapshot()[item.id]?.title == "新しい題")
        try FileManager.default.removeItem(at: url)
        #expect(try store.snapshot()[item.id] == nil)
    }

    @Test func reportsConflictCopiesAndInvalidFiles() throws {
        let item = try store.add(title: "タスク")
        let copy = "\(item.id) (競合コピー).md"
        try FileManager.default.copyItem(at: fixture.paths.taskFile(item.id), to: fixture.paths.tasks.appending(path: copy))
        try Data([0xFF, 0xFE]).write(to: fixture.paths.tasks.appending(path: "壊れた.md"))
        #expect(try store.snapshot().allItems.count == 1)
        let problems = try store.problems()
        #expect(problems.first { $0.kind == .conflict }?.taskId == item.id)
        #expect(problems.count == 2)

        try FileManager.default.removeItem(at: fixture.paths.tasks.appending(path: copy))
        #expect(try store.problems().count == 1)
        #expect(try store.snapshot().allItems.count == 1)
    }

    @Test func indexCanBeLost() throws {
        let item = try store.add(title: "残る")
        let other = ToddPaths(dataRoot: fixture.paths.dataRoot, localRoot: fixture.root.appending(path: "other"))
        try FileManager.default.createDirectory(at: other.localRoot, withIntermediateDirectories: true)
        try Data("これはSQLiteではない".utf8).write(to: other.index)
        let recovered = try Fixture.makeStore(other, fixture.clock)
        #expect(try recovered.snapshot()[item.id] == item)
        try recovered.rebuildIndex()
        #expect(try recovered.snapshot().allItems == [item])
    }

    @Test func orphansAndUnknownGroupsStayVisible() throws {
        let parent = try store.add(title: "親")
        let child = try store.add(title: "子", to: .parent(parent.id))
        try FileManager.default.removeItem(at: fixture.paths.taskFile(parent.id))
        let stray = try store.add(title: "迷子")
        try fixture.text(stray.id).replacing("group: draft", with: "group: unknown")
            .write(to: fixture.paths.taskFile(stray.id), atomically: true, encoding: .utf8)
        #expect(Set(try fixture.titles(.builtIn(.later))) == ["子", "迷子"])
        #expect(try store.move(child.id, to: .group(.builtIn(.draft))).parent == nil)
    }

    @Test func concurrentWritersDoNotLoseChanges() async throws {
        let item = try store.add(title: "共有")
        let paths = fixture.paths, clock = fixture.clock
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<24 {
                group.addTask {
                    let store = try Fixture.makeStore(paths, clock)
                    try store.setSection(item.id, .log, to: "- \(number)", append: true)
                    try store.add(title: "\(number)")
                }
            }
            try await group.waitForAll()
        }
        let log = try #require(try store.body(of: item.id).section(.log))
        #expect(Set(log.split(separator: "\n")) == Set((0..<24).map { "- \($0)" }))
        let orders = try store.snapshot().openTasks(in: .builtIn(.draft)).map(\.order)
        #expect(orders.count == 25 && Set(orders).count == 25)
    }
}
