import AppKit
import Foundation
import Synchronization
import Testing
@testable import ToddCore
@testable import ToddUI

/// 独立した保存先と設定。終わったら消す。
final class Scratch {
    let root = URL.temporaryDirectory.appending(path: "todd-ui-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let store: TaskStore
    let defaults: UserDefaults
    private let suite: String

    init() throws {
        store = try TaskStore(paths: ToddPaths(
            dataRoot: root.appending(path: "data", directoryHint: .isDirectory),
            localRoot: root.appending(path: "local", directoryHint: .isDirectory)
        ))
        suite = "todd-tests-\(UUIDv7.generate())"
        defaults = UserDefaults(suiteName: suite)!
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

/// 条件が成り立つまで、最大5秒待つ。
@MainActor
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<250 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@Suite struct DropPlanTests {
    let scratch: Scratch
    let a, b, c, child, done: TaskItem
    let snapshot: TaskSnapshot

    init() throws {
        scratch = try Scratch()
        let store = scratch.store
        a = try store.add(title: "a")
        b = try store.add(title: "b")
        c = try store.add(title: "c")
        child = try store.add(title: "子", to: .parent(b.id))
        done = try store.complete(try store.add(title: "完了").id)
        snapshot = try store.snapshot()
    }

    func plan(_ item: TaskItem, _ target: OutlineKey, _ index: Int?) -> DropPlan? {
        DropPlan(dragging: item.id, onto: target, at: index, in: snapshot, tree: snapshot.tree())
    }

    @Test func dropsIntoGroups() {
        #expect(plan(a, .group(.builtIn(.today)), nil)?.destination == .group(.builtIn(.today)))
        #expect(plan(c, .group(.builtIn(.draft)), 1)?.position == .before(b.id))
        // 自分自身の直前に落としたら、その次のタスクの前とみなす。
        #expect(plan(a, .group(.builtIn(.draft)), 0)?.position == .before(b.id))
        #expect(plan(a, .group(.builtIn(.draft)), 3)?.position == .last)
        #expect(plan(a, .group(.builtIn(.done)), nil) == nil)
    }

    @Test func dropsOntoTasks() {
        #expect(plan(a, .task(b.id), nil)?.destination == .parent(b.id))
        #expect(plan(a, .task(b.id), 0)?.position == .before(child.id))
        #expect(plan(a, .task(a.id), nil) == nil)
        #expect(plan(a, .task(child.id), nil) == nil)
        #expect(plan(b, .task(a.id), nil) == nil)
        #expect(plan(a, .task(done.id), nil) == nil)
        #expect(plan(done, .group(.builtIn(.draft)), nil) == nil)
    }
}

@MainActor
@Suite struct AppModelTests {
    let scratch: Scratch
    let model: AppModel

    init() throws {
        scratch = try Scratch()
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            // タスクの操作のテストでは、AIを動かさない。
            chat: ChatController(tasks: scratch.store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] })
        )
    }

    @Test func reflectsChangesMadeByOtherProcesses() async throws {
        await model.start()
        let item = try scratch.store.add(title: "CLIで追加")
        #expect(await eventually { model.snapshot?[item.id] != nil })
        try scratch.store.selectTask(item.id)
        #expect(await eventually { model.selection == .task(item.id) && model.editor.document == .task(item.id) })
        try scratch.store.setSection(item.id, .status, to: "AIが更新")
        #expect(await eventually { model.editor.sections[.status]?.text == "AIが更新" })
    }

    @Test func createsSelectsAndDeletes() async throws {
        await model.start()
        model.addTask(title: "新しいタスク", parent: nil)
        #expect(await eventually { model.selectedTask?.title == "新しいタスク" })
        let id = try #require(model.selectedTask?.id)
        #expect(await eventually { try! scratch.store.selectedTask() == id })

        model.delete(id)
        #expect(await eventually { model.selection == nil && model.deletedTasks.map(\.id) == [id] })
        model.restore(id)
        #expect(await eventually { model.selection == .task(id) })
        #expect(model.errorMessage == nil)
    }

    @Test func asksBeforeCompletingOpenSubtasks() async throws {
        let parent = try scratch.store.add(title: "親")
        try scratch.store.add(title: "子", to: .parent(parent.id))
        await model.start()
        model.complete(parent)
        #expect(model.pendingCompletion == parent)
        model.complete(parent.id, includingSubtasks: true)
        #expect(await eventually { model.snapshot?[parent.id]?.isDone == true })
    }

    @Test func datedGroupsOpenDailyNotes() async throws {
        await model.start()
        let today = try #require(model.snapshot?.today)
        model.select(.group(.builtIn(.today)))
        #expect(await eventually { model.editor.document == .daily(today) })
        model.editor.daily.textView.insertText("今日のNote", replacementRange: NSRange(location: 0, length: 0))
        model.select(.group(.builtIn(.draft)))
        #expect(await eventually { model.editor.document == nil })
        #expect(try scratch.store.dailyNote(today) == "今日のNote")
    }

    @Test func outlineKeepsExpansionAndSelection() async throws {
        let parent = try scratch.store.add(title: "親")
        let child = try scratch.store.add(title: "子", to: .parent(parent.id))
        await model.start()
        let outline = OutlineCoordinator(model: model, defaults: scratch.defaults)
        outline.update(tree: model.tree, selection: .task(child.id))
        func titles() -> [String] {
            (0..<outline.outline.numberOfRows).map {
                (outline.outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as! OutlineCell).label.stringValue
            }
        }
        #expect(titles().prefix(4) == ["Done", "Draft", "親", "子"])
        #expect(outline.outline.selectedRow == 3)

        let row = outline.outline.item(atRow: 2)
        outline.outline.collapseItem(row)
        try scratch.store.add(title: "別")
        await model.refresh()
        outline.update(tree: model.tree, selection: nil)
        #expect(titles().prefix(4) == ["Done", "Draft", "親", "別"])
        #expect(outline.outline.item(atRow: 2) as AnyObject === row as AnyObject)
    }

    @Test func waitingStatesKeepTheirTextStyleInTheSidebar() async throws {
        let ai = try scratch.store.add(title: "AI待ち")
        let owner = try scratch.store.add(title: "オーナー待ち")
        try scratch.store.setWaiting(ai.id, .ai)
        try scratch.store.setWaiting(owner.id, .owner)
        await model.start()
        let outline = OutlineCoordinator(model: model, defaults: scratch.defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView()
        scroll.documentView = outline.outline
        window.contentView = scroll
        outline.update(tree: model.tree, selection: nil)
        window.layoutIfNeeded()
        window.displayIfNeeded()

        func attributes(_ title: String) throws -> [NSAttributedString.Key: Any] {
            let cells = (0..<outline.outline.numberOfRows).compactMap {
                outline.outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? OutlineCell
            }
            let cell = try #require(cells.first { $0.label.stringValue == title })
            return cell.label.attributedStringValue.attributes(at: 0, effectiveRange: nil)
        }
        #expect(try attributes("AI待ち")[.obliqueness] != nil)
        let font = try #require(try attributes("オーナー待ち")[.font] as? NSFont)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        window.close()
    }

    @Test func refusesLinksWithUnsafeSchemes() throws {
        for allowed in ["https://example.com", "HTTP://example.com", "mailto:a@example.com"] {
            #expect(ExternalLink.isAllowed(try #require(URL(string: allowed))))
        }
        for refused in ["file:///Applications/Calculator.app", "smb://host/share", "x-app:run", "/etc/hosts"] {
            let url = try #require(URL(string: refused))
            #expect(!ExternalLink.isAllowed(url))
            model.errorMessage = nil
            _ = model.editor.note.textView(model.editor.note.textView, clickedOnLink: url, at: 0)
            #expect(model.errorMessage != nil)
        }
    }

    @Test func ownersLinksGetTheirTitlesFromThePage() async throws {
        let item = try scratch.store.add(title: "a")
        let html = Data("<html><head><title>\n 仕様 &amp; 設計 </title></head>".utf8)
        let requests = Mutex<[String]>([])
        let model = try AppModel(
            store: scratch.store, defaults: scratch.defaults, chat: ChatController(tasks: scratch.store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] }),
            sites: SiteInformation(folder: scratch.root.appending(path: "favicons")) { url, _ in
                requests.withLock { $0.append(url.absoluteString) }
                // ログイン画面に移されたページの題名は使わない。
                let final = url.path == "/private" ? URL(string: "https://login.example.net/")! : url
                return (html, HTTPURLResponse(url: final, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html; charset=utf-8"])!)
            }
        )
        await model.start()
        func links() -> [TaskBody.ReferenceLink] { try! scratch.store.body(of: item.id).referenceLinks }
        model.addLink("example.com/a", title: "", to: item.id)
        #expect(await eventually { links().map(\.title) == ["仕様 & 設計"] })
        model.addLink("https://example.com/private", title: "", to: item.id)
        #expect(await eventually { requests.withLock { $0.contains("https://example.com/private") } })
        model.updateLink(links()[0], "https://example.com/b", title: "変えた", in: item.id)
        #expect(await eventually { links().map(\.title) == ["変えた", "https://example.com/private"] })
        model.deleteLink(links()[0], in: item.id)
        #expect(await eventually { links().count == 1 })

        // AIが加えたリンクでは、アイコンの場所だけに接続する。
        requests.withLock { $0 = [] }
        _ = model.sites.icon(for: URL(string: "https://evil.example.com/?secret=1")!)
        #expect(await eventually { requests.withLock { $0 } == ["https://evil.example.com/favicon.ico"] })
        requests.withLock { $0 = [] }
        for local in ["http://localhost:8080/", "http://192.168.1.1/", "http://127.1/", "http://[::1]/", "http://nas.local/", "http://intranet/", "http://2130706433/", "http://nas.loc%61l/"] {
            #expect(SiteInformation.isLocal(URL(string: local)!))
            _ = model.sites.icon(for: URL(string: local)!)
        }
        #expect(!SiteInformation.isLocal(URL(string: "https://example.com/")!))
        for (from, to, allowed) in [
            ("https://example.com/", "https://cdn.example.net/", true), ("http://localhost/", "http://localhost/login", true),
            ("https://example.com/", "http://192.168.1.1/", false), ("http://a_b.example.com/", "http://192.168.1.1/", false),
        ] {
            #expect(SiteInformation.canRedirect(from: URL(string: from)!, to: URL(string: to)!) == allowed)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(requests.withLock { $0.isEmpty })
        for refused in ["", "a b", "file:///etc/hosts", "word"] { #expect(AppModel.completedURL(refused) == nil) }
    }

    @Test func sendsDraftsToScheduledGroups() async throws {
        let draft = try scratch.store.add(title: "下書き")
        let child = try scratch.store.add(title: "子", to: .parent(draft.id))
        await model.start()
        #expect(model.sendTargets(for: draft).map(\.id) == [.builtIn(.today), .builtIn(.tomorrow), .builtIn(.later)])
        #expect(model.sendTargets(for: child).isEmpty)

        model.select(.task(draft.id))
        for target in [BuiltInGroup.today, .tomorrow, .later] {
            model.send(draft.id, to: .builtIn(target))
            #expect(await eventually { model.snapshot.map { $0.group(of: $0[draft.id]!) } == .builtIn(target) })
            #expect(model.sendTargets(for: try #require(model.selectedTask)).isEmpty)
        }
        #expect(model.selection == .task(draft.id))
        #expect(model.snapshot?.subtasks(of: draft.id).map(\.id) == [child.id])
    }

    @Test func clickingGroupNamesTogglesThem() async throws {
        let parent = try scratch.store.add(title: "親")
        try scratch.store.add(title: "子", to: .parent(parent.id))
        await model.start()
        let coordinator = OutlineCoordinator(model: model, defaults: scratch.defaults)
        let outline = coordinator.outline
        coordinator.update(tree: model.tree, selection: nil)
        let draft = 1, task = 2
        func isOpen(_ row: Int) -> Bool { outline.isItemExpanded(outline.item(atRow: row)) }

        // マウスイベントを流すと、AppKitがテストの実行ループを止め、途中で正常終了してしまう。
        // そのため、クリックとの接続と、行ごとの動作を分けて確かめる。
        #expect(outline.target === coordinator)
        #expect(outline.action == #selector(OutlineCoordinator.toggleClickedGroup))

        #expect(isOpen(draft) && isOpen(task))
        coordinator.toggleGroup(atRow: task)
        #expect(isOpen(task))
        // 実際のクリックと同じく、選択が変わってから開閉の処理が呼ばれる。
        func click(_ row: Int) {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            coordinator.toggleGroup(atRow: row)
        }
        click(task)
        click(draft)
        #expect(isOpen(draft))
        #expect(model.selection == .group(.builtIn(.draft)))
        click(draft)
        #expect(!isOpen(draft))
        #expect(scratch.defaults.stringArray(forKey: "collapsedRows")?.contains("group:draft") == true)
        click(draft)
        #expect(isOpen(draft))

        // 閉じているグループは、ほかの行から移ってきたクリックでも開く。
        click(draft)
        click(0)
        click(draft)
        #expect(isOpen(draft))
        coordinator.toggleGroup(atRow: -1)
    }
}
