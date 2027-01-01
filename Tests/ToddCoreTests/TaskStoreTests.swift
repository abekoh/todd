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
        let body = try store.body(of: first.id)
        #expect(body.logs == [LogEntry(timestamp: "2026-12-12 10:00", from: "TODD", detail: "タスクを作成した")])
        #expect(body.notes == [.first])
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

    @Test func purgingRemovesTrashedSubtasksToo() throws {
        let parent = try store.add(title: "親")
        let early = try store.add(title: "先に削除", to: .parent(parent.id))
        let child = try store.add(title: "子", to: .parent(parent.id))
        let other = try store.add(title: "別")
        try store.delete(early.id)
        fixture.clock.set("2026-12-12T11:00:00+09:00")
        try store.delete(parent.id)
        fixture.clock.set("2026-12-12T12:00:00+09:00")
        try store.delete(other.id)

        // 単独で削除したサブタスクは直下に、同時に削除したものは親の下に置く。新しいものが上になる。
        let tree = TrashNode.tree(of: try store.deletedTasks())
        #expect(tree.map(\.task.id) == [other.id, parent.id, early.id])
        #expect(tree[1].subtasks.map(\.id) == [child.id])

        #expect(try store.purge(parent.id).count == 3)
        #expect(try store.deletedTasks().map(\.id) == [other.id])
        #expect(throws: ToddError.self) { try store.purge(parent.id) }
        #expect(throws: ToddError.self) { try store.restore(early.id) }
    }

    @Test func purgingRemovesAttachments() throws {
        let item = try store.add(title: "添付"), kept = try store.add(title: "残す")
        let files = try [item, kept].map { try store.attach(png: Data("a".utf8), to: .task($0.id)) }
        try store.delete(item.id)
        try store.delete(kept.id)
        try store.purge(item.id)
        let folder = fixture.paths.trashedAttachments
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: item.id).path))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "\(kept.id)/\(files[1].name)").path))
    }

    @Test func tasksExpireSevenDaysAfterDeletion() throws {
        let item = try store.add(title: "期限"), unknown = try store.add(title: "日時なし"), broken = try store.add(title: "読めない日時")
        for id in [item.id, unknown.id, broken.id] { try store.delete(id) }
        func rewrite(_ id: String, _ line: String) throws {
            let url = fixture.paths.trashFile(id)
            let text = try String(contentsOf: url, encoding: .utf8)
            try text.replacing(/deletedAt: .*\n/, with: line).write(to: url, atomically: true, encoding: .utf8)
        }
        try rewrite(unknown.id, "")
        try rewrite(broken.id, "deletedAt: いつか\n")
        fixture.clock.set("2026-12-19T09:59:59+09:00")
        #expect(try store.expiredTasks().isEmpty)
        fixture.clock.set("2026-12-19T10:00:00+09:00")
        #expect(try store.expiredTasks().map(\.id) == [item.id])
        fixture.clock.set("2027-12-19T10:00:00+09:00")
        #expect(try store.expiredTasks().map(\.id) == [item.id])
        #expect(try store.deletedTasks().count == 3)
    }

    @Test func sectionsLinksAndBacklinks() throws {
        let target = try store.add(title: "対象")
        let source = try store.add(title: "元")
        try store.setSection(source.id, .context, to: "[[\(target.id)|対象]] の続き")
        #expect(try store.backlinks(to: target.id) == [source.id])

        try store.addLink(source.id, url: "https://example.com/a_(b)", title: "資料[1]\n続き")
        try store.addLink(source.id, url: "https://example.com/a_(b)")
        #expect(try store.body(of: source.id).section(.links) == "- [資料\\[1\\] 続き](https://example.com/a_%28b%29)")
        #expect(throws: ToddError.self) { try store.addLink(source.id, url: "例") }
    }

    @Test func recordsOperationsInTheLog() throws {
        let parent = try store.add(title: "親")
        let child = try store.add(title: "子")
        func details(_ id: String) throws -> [String] { try store.body(of: id).logs.dropFirst().map(\.detail) }
        try store.move(parent.id, to: .group(.builtIn(.today)))
        // 並べ替えや、題名と待ち状態の変更は書かない。
        try store.move(parent.id)
        try store.edit(parent.id, .init(title: "新しい親"))
        try store.setWaiting(parent.id, .ai)
        try store.move(child.id, to: .parent(parent.id))
        try store.complete(parent.id, includingSubtasks: true)
        try store.reopen(parent.id)
        #expect(try details(parent.id) == ["Todayに移した", "完了にした", "完了を取り消した"])
        #expect(try details(child.id) == ["「新しい親」のサブタスクにした", "完了にした"])
        #expect(throws: ToddError.self) { try store.addLog(parent.id, from: "TODD", " \n") }
    }

    @Test func frontmatterEditsFollowTheSameRulesAsOperations() throws {
        let parent = try store.add(title: "親"), child = try store.add(title: "子", to: .parent(parent.id))
        func edit(_ id: String, _ old: String, _ new: String) throws {
            let base = try store.content(of: id).frontmatter
            #expect(base.contains(old))
            try store.saveFrontmatter(id, base.replacing(old, with: new), base: base)
        }
        try edit(parent.id, "group: draft", "group: later")
        #expect(try fixture.titles(.builtIn(.later)) == ["親"])
        #expect(try store.body(of: parent.id).logs.last?.detail == "Laterに移した")
        // 未完了のサブタスクを残したまま、親だけを完了にはできない。
        #expect(throws: ToddError.self) { try edit(parent.id, "group: later", "group: later\ndoneAt: 2026-12-12T10:00:00+09:00") }
        #expect(throws: ToddError.self) { try edit(child.id, "type: other", "type: other\ngroup: later") }
        #expect(throws: ToddError.self) { try edit(parent.id, "title: 親", "title: ''") }
        try store.complete(parent.id, includingSubtasks: true)
        let base = try store.content(of: child.id).frontmatter
        #expect(throws: ToddError.self) {
            try store.saveFrontmatter(child.id, base.split(separator: "\n").filter { !$0.hasPrefix("doneAt") }.joined(separator: "\n"), base: base)
        }
    }

    @Test func ownerAndAIWriteDifferentNotes() throws {
        let id = try store.add(title: "a").id
        func notes() throws -> [TaskNote] { try store.body(of: id).notes }
        // 画面で書いている間にAIが先にNoteを足しても、互いに消さない。
        try store.writeNote(id, title: "Plan", content: "1. 調べる")
        #expect(try store.saveNote(id, "# Note\n\n自分", base: .first, at: 0) == 0)
        try store.writeNote(id, title: "Plan", content: "1. 作る")
        #expect(try notes().map(\.text) == ["# Note\n\n自分", "# Plan\n#ai-generated\n\n1. 作る"])

        #expect(try store.addNote(id) == 2)
        #expect(try notes().map(\.title) == ["Note", "Plan", "Note 2"])
        // 「---」を書いたら、そこから次のNoteになる。
        #expect(try store.saveNote(id, "# Note 2\n\n前\n\n---\n# 続き", base: notes()[2], at: 2) == 3)
        #expect(try notes().map(\.title) == ["Note", "Plan", "Note 2", "続き"])
        try store.moveNote(id, notes()[3], from: 3, to: 1)
        #expect(try notes().map(\.title) == ["Note", "続き", "Plan", "Note 2"])
        try store.deleteNote(id, notes()[1], at: 1)

        #expect(throws: ToddError.self) { try store.deleteNote(id, notes()[0], at: 0) }
        #expect(throws: ToddError.self) { try store.moveNote(id, notes()[1], from: 1, to: 0) }
        #expect(throws: ToddError.self) { try store.deleteNote(id, .first, at: 1) }
        #expect(throws: ToddError.self) { try store.writeNote(id, title: "Plan", content: "a\n---\nb") }
        #expect(throws: ToddError.self) { try store.writeNote(id, title: "ない", content: "a", ownedByOwner: true) }
        #expect(throws: ToddError.self) { try store.writeNote(id, title: "\u{301}Plan", content: "a") }
        #expect(throws: ToddError.self) { try store.deleteAINote(id, title: "Note") }
        // AIが同じ題で書いても、オーナーのNoteは変わらない。
        try store.writeNote(id, title: "Note", content: "AI")
        #expect(try notes()[0].text == "# Note\n\n自分" && notes().count == 4)
        try store.writeNote(id, title: "Note", content: "頼まれた", ownedByOwner: true)
        #expect(try notes()[0].text == "# Note\n\n頼まれた")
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

    @Test func timelineTabsAreOrderedByTheSavedOrder() throws {
        #expect(Configuration.ordered(["todd", "github", "gmail"], by: []) == ["todd", "github", "gmail"])
        // このMacにないプラグインのIDは、動かしても残す。
        try store.updateConfiguration { $0.timelineTabs = ["gmail", "elsewhere", "todd"] }
        try store.updateConfiguration { $0.moveTimelineTab("github", to: "gmail", shown: ["todd", "github", "gmail"]) }
        let tabs = try store.configuration().timelineTabs
        #expect(tabs == ["github", "gmail", "elsewhere", "todd"])
        #expect(Configuration.ordered(["todd", "new", "gmail", "github"], by: tabs) == ["github", "gmail", "todd", "new"])
        #expect(try String(contentsOf: fixture.paths.config, encoding: .utf8) == "timelineTabs:\n- github\n- gmail\n- elsewhere\n- todd\n")
        try "timelineTabs: [gmail, todd, gmail]\n".write(to: fixture.paths.config, atomically: true, encoding: .utf8)
        #expect(try store.configuration().timelineTabs == ["gmail", "todd"])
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

@Suite struct AttachmentTests {
    let fixture: Fixture
    var store: TaskStore { fixture.store }
    var root: URL { fixture.paths.attachments }

    init() throws { fixture = try Fixture() }

    func source(_ name: String, _ text: String = "内容") throws -> URL {
        let url = fixture.root.appending(path: "source/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// リンクの宛先だけを取り出す。
    func destination(_ attachment: ToddCore.Attachment) throws -> String {
        String(try #require(attachment.link.firstMatch(of: /\]\(([^\s()]+)\)$/)).1)
    }

    @Test func copiesWithoutOverwriting() throws {
        let id = try store.add(title: "a").id, file = try source("図 (1)#50%.txt", "1")
        let first = try store.attach([file], to: .task(id))[0]
        #expect(first.name == "図 (1)#50%.txt" && first.link == "[図 (1)#50%.txt](../attachments/\(id)/図%20%281%29%2350%25.txt)")
        _ = try source("図 (1)#50%.txt", "2")
        let second = try store.attach([file, file], to: .task(id))
        #expect(second.map(\.name) == ["図 (1)#50%-2.txt", "図 (1)#50%-3.txt"])
        #expect(try String(contentsOf: first.url, encoding: .utf8) == "1" && String(contentsOf: second[0].url, encoding: .utf8) == "2")
        #expect(FileManager.default.fileExists(atPath: file.path))
        for attachment in [first] + second {
            #expect(try fixture.paths.attachment(at: destination(attachment)).lastPathComponent == attachment.name)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.paths.temporary.path).isEmpty)
    }

    @Test func refusesWhatCannotBeAttached() throws {
        let id = try store.add(title: "a").id, file = try source("a.txt")
        // 1つでも添付できなければ、ほかも添付しない。
        for bad in [file.deletingLastPathComponent(), fixture.root.appending(path: "ない")] {
            #expect(throws: ToddError.self) { try store.attach([file, bad], to: .task(id)) }
        }
        #expect(throws: ToddError.self) { try store.attach([file], to: .task("ない")) }
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(throws: ToddError.self) { try ToddCore.Attachment.fileName("..") }
        #expect(try ToddCore.Attachment.fileName("../a\nb") == "..-a-b")
        // 添付のフォルダが外へのリンクに置き換えられていても、外には書かない。
        let outside = fixture.root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appending(path: id), withDestinationURL: outside)
        #expect(throws: ToddError.self) { try store.attach([file], to: .task(id)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func dailyNotesAndPastedImages() throws {
        let target = ToddCore.Attachment.Target.daily(LocalDate("2026-12-12")!)
        #expect(try store.attach([source("a.txt")], to: target)[0].link == "[a.txt](../attachments/2026-12-12/a.txt)")
        #expect(try store.attach(png: Data([1]), to: target).name == "image-20261212-100000.png")
        #expect(try store.attach(png: Data([2]), to: target).name == "image-20261212-100000-2.png")
        #expect(try store.snapshot().allItems.isEmpty && store.problems().isEmpty)
    }

    @Test func followsDeletionAndRestoration() throws {
        let parent = try store.add(title: "親"), child = try store.add(title: "子", to: .parent(parent.id))
        let files = try [parent, child].map { try store.attach([source("a.txt", $0.title)], to: .task($0.id))[0] }
        try store.delete(parent.id)
        #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.url.path) })
        #expect(try store.deletedTasks().count == 2)
        // 削除したあとに同期で届いたファイルも、失わない。
        let late = root.appending(path: parent.id)
        try FileManager.default.createDirectory(at: late, withIntermediateDirectories: true)
        try "遅れて届いた".write(to: late.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        try store.restore(parent.id)
        #expect(try String(contentsOf: files[1].url, encoding: .utf8) == "子")
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: late.path)) == ["a.txt", "a-2.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.paths.trashedAttachments.path).isEmpty)
    }

    /// 置き換えられたリンクをたどって、外のファイルを動かさない。断ったら、タスクも元のまま残す。
    @Test func deletionAndRestorationDoNotFollowLinks() throws {
        let manager = FileManager.default, id = try store.add(title: "a").id
        let outside = try source("keep.txt").deletingLastPathComponent()
        for link in [fixture.paths.trash, root, root.appending(path: id), fixture.paths.trashedAttachments, fixture.paths.trashedAttachments.appending(path: id)] {
            try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: link, withDestinationURL: outside)
            #expect(throws: ToddError.self) { try store.delete(id) }
            #expect(try store.snapshot()[id] != nil && store.deletedTasks().isEmpty)
            try manager.removeItem(at: link)
        }
        try store.delete(id)
        try? manager.removeItem(at: root)
        try manager.createSymbolicLink(at: root, withDestinationURL: outside)
        #expect(throws: ToddError.self) { try store.restore(id) }
        #expect(try store.snapshot()[id] == nil && store.deletedTasks().count == 1)
        #expect(try manager.contentsOfDirectory(atPath: outside.path) == ["keep.txt"])
    }

    @Test func opensOnlyFilesInsideTheFolder() throws {
        let id = try store.add(title: "a").id, secret = try source("secret.txt")
        _ = try store.attach([secret], to: .task(id))
        let folder = root.appending(path: id)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link.txt"), withDestinationURL: secret)
        let prefix = "../attachments/\(id)/"
        #expect(try fixture.paths.attachment(at: prefix + "secret.txt").lastPathComponent == "secret.txt")
        for bad in ["link.txt", "../../tasks/\(id).md", "%2E%2E/%2E%2E/tasks/\(id).md", "..%2F..%2Ftasks/\(id).md", "none.txt", "", "a%00b"] {
            #expect(throws: ToddError.self, "\(bad)") { try fixture.paths.attachment(at: prefix + bad) }
        }
        #expect(throws: ToddError.self) { try fixture.paths.attachment(at: "/etc/hosts") }
    }

    @Test func doesNotRunPrograms() throws {
        for name in ["a.txt", "a.png", "a.pdf", "a.csv", "a.xlsx", "a.zip", "名前だけ"] {
            #expect(ToddCore.Attachment.opensDirectly(try source(name)), "\(name)")
        }
        for name in ["a.command", "a.SH", "a.py", "a.terminal", "a.webloc", "a.fileloc", "a.dmg", "a.pkg", "a.mobileconfig", "a.scpt", "a.jar", "a.pyw", "a.html", "a.svg", "a.webarchive", "a.xml", "a.unknown"] {
            #expect(!ToddCore.Attachment.opensDirectly(try source(name)), "\(name)")
        }
        // 権限を保つので、拡張子のないプログラムは実行できるままコピーされる。写真などは、権限があっても開ける。
        for (name, opens) in [("program", false), ("program.unknown", false), ("photo.png", true)] {
            let url = try source(name)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            #expect(ToddCore.Attachment.opensDirectly(url) == opens, "\(name)")
        }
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
                    try store.addLog(item.id, from: "Herdr", "\(number)")
                    try store.add(title: "\(number)")
                }
            }
            try await group.waitForAll()
        }
        let logs = try store.body(of: item.id).logs.filter { $0.from == "Herdr" }
        #expect(logs.count == 24 && Set(logs.map(\.detail)) == Set((0..<24).map(String.init)))
        let orders = try store.snapshot().openTasks(in: .builtIn(.draft)).map(\.order)
        #expect(orders.count == 25 && Set(orders).count == 25)
    }
}
