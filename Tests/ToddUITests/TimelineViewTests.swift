import AppKit
import SwiftUI
import Testing
@testable import ToddCore
@testable import ToddUI

@MainActor
@Suite struct TimelineViewTests {
    let scratch: Scratch
    let model: AppModel
    var timeline: TimelineController { model.timeline }

    /// 呼ばれるたびに、2件を返すプラグインを置く。
    init() throws {
        scratch = try Scratch()
        let paths = scratch.store.paths
        try Self.addPlugin("sample", to: paths)
        try Self.addPlugin("other", to: paths)
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            chat: ChatController(tasks: scratch.store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: paths, loadEnvironment: { ["PATH": "/usr/bin:/bin"] })
        )
    }

    private static func addPlugin(_ id: String, to paths: ToddPaths) throws {
        let folder = paths.plugins.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
            id: \(id)
            name: 見本
            version: 0.1.0
            protocolVersion: 1
            icon: envelope
            executable: ./run
            """.write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        let run = folder.appending(path: "run")
        try """
            #!/bin/sh
            now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
            echo '{"cursor":null,"items":[{"externalId":"a","occurredAt":"'$now'","title":"設計レビューのお願い","url":"https://example.com/a","author":"山田"},'
            echo '{"externalId":"b","occurredAt":"2026-01-01T00:00:00Z","title":"古い"},{"externalId":"c","occurredAt":"'$now'","title":"リンクなし"}]}'
            """.write(to: run, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path)
    }

    private func entry(_ id: String) -> TimelineEntry? { timeline.entries.first { $0.externalId == id } }

    private func startWithEntries() async throws -> TimelineEntry {
        await model.start()
        #expect(timeline.enabledPlugins.isEmpty && timeline.entries.isEmpty)
        let plugin = try #require(timeline.catalog["sample"])
        model.enable(plugin, true)
        #expect(await eventually { timeline.entries.count == 2 && timeline.fetching.isEmpty })
        return try #require(entry("a"))
    }

    @Test func dropsTaskEventIntoChatWithoutSending() async throws {
        try scratch.store.add(title: "調査")
        await model.refresh()
        let event = try #require(timeline.visible.first)
        let terminal = ChatTerminal(
            executable: "/bin/sh", arguments: ["-c", "echo ready; exec cat"], environment: [:], folder: scratch.store.paths.dataRoot,
            openLink: { _ in }, reference: model.chat.dropReference, typed: {}, resized: { _ in }, ended: {}
        )
        defer { terminal.close() }
        let view = terminal.view
        let drag = FakeDrag(files: [], at: .zero, in: view)
        drag.draggingPasteboard.setString(event.id, forType: .toddTimeline)
        // loginの起動メッセージが入力の途中に混ざらないように、catが動くまで待つ。
        #expect(await eventually { view.screenText()?.contains("ready") == true })
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.performDragOperation(drag))
        // 改行を送るとcatが同じ文字列をもう一度出力する。
        let input = "TODDのタイムライン項目 \(event.id)"
        #expect(await eventually { view.screenText()?.contains(input) == true })
        view.insertText("続き", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(await eventually { view.screenText()?.contains(input + " 続き") == true })
    }

    @Test func dropsTreeTaskIntoChatExceptTrashed() async throws {
        let task = try scratch.store.add(title: "調査")
        await model.refresh()
        let terminal = ChatTerminal(
            executable: "/bin/sh", arguments: ["-c", "echo ready; exec cat"], environment: [:], folder: scratch.store.paths.dataRoot,
            openLink: { _ in }, reference: model.chat.dropReference, typed: {}, resized: { _ in }, ended: {}
        )
        defer { terminal.close() }
        let view = terminal.view
        let drag = FakeDrag(files: [], at: .zero, in: view)
        drag.draggingPasteboard.setString(task.id, forType: .toddTask)
        #expect(await eventually { view.screenText()?.contains("ready") == true })
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.performDragOperation(drag))
        view.insertText("続き", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(await eventually { view.screenText()?.contains("TODDのタスク \(task.id) 続き") == true })

        model.delete(task.id)
        #expect(await eventually { model.deletedTasks.map(\.id) == [task.id] })
        #expect(view.draggingEntered(drag) == [])
        #expect(!view.performDragOperation(drag))
    }

    @Test func taskEventsAndDrops() async throws {
        let tasks = scratch.store
        let source = try tasks.add(title: "調査")
        await model.refresh()
        let event = try #require(timeline.visible.first)
        #expect(event.sourceTaskID == source.id)
        #expect(timeline.reference(to: event) == "TODDのタイムライン項目 \(event.id)")
        timeline.filter = .plugin("todd")
        let table = TimelineCoordinator(model: model)
        table.update(timeline.visible)
        let item = try #require(table.tableView(table.table, pasteboardWriterForRow: 0) as? NSPasteboardItem)
        #expect(item.string(forType: .string) == "[[\(source.id)|調査]]")
        table.click(event.id)
        _ = table.table.sendAction(table.table.doubleAction, to: table)
        #expect(model.selectedTask?.id == source.id)

        let outline = OutlineCoordinator(model: model)
        let view = outline.outline
        let drag = FakeDrag(files: [], at: .zero, in: view)
        drag.draggingPasteboard.writeObjects([item])
        let on = NSOutlineViewDropOnItemIndex
        #expect(outline.outlineView(view, acceptDrop: drag, item: nil, childIndex: on))
        #expect(model.newTask?.entry == event)
        let draft = try timeline.store.addTask(from: event, to: tasks)
        let link = try #require(tasks.body(of: draft.id).referenceLinks.first)
        #expect(link.destination == .task(source.id))
        try tasks.deleteLink(draft.id, link)
        await model.refresh()
        outline.update(tree: model.tree, selection: nil)
        let rows = (0..<view.numberOfRows).compactMap { view.item(atRow: $0) as? OutlineRow }
        let target = try #require(rows.first { row in
            if case .task(let task) = row.content { return task.id == draft.id }
            return false
        })
        #expect(outline.outlineView(view, validateDrop: drag, proposedItem: target, proposedChildIndex: on) == .copy)
        #expect(outline.outlineView(view, acceptDrop: drag, item: target, childIndex: on))
        #expect(await eventually { (try? tasks.body(of: draft.id).referenceLinks) == [link] })
        try tasks.deleteLink(draft.id, link)
        model.select(.task(draft.id))
        let area = TimelineDropArea.Area()
        area.drop = model.addLink(entry:)
        #expect(area.performDragOperation(drag))
        #expect(await eventually { (try? tasks.body(of: draft.id).referenceLinks) == [link] })
        try tasks.addLink(draft.id, toTask: source.id)
        try tasks.addLink(source.id, toTask: source.id)
        #expect(try tasks.body(of: draft.id).referenceLinks == [link])
        #expect(try tasks.body(of: source.id).referenceLinks.isEmpty)
        try tasks.updateConfiguration { $0.showToddEvents = false }
        await model.refresh()
        #expect(timeline.filter == .all && timeline.visible.isEmpty)
        try tasks.addLog(source.id, from: "TODD", "再開")
        try tasks.updateConfiguration { $0.showToddEvents = true }
        await model.refresh()
        #expect(timeline.visible.contains { $0.summary == "再開" })
        try tasks.delete(source.id)
        await model.refresh()
        #expect(!timeline.visible.contains { $0.sourceTaskID == source.id })
        _ = try tasks.restore(source.id)
        await model.refresh()
        #expect(timeline.visible.contains { $0.id == event.id })
    }

    @Test func reordersTabsAndKeepsHiddenOnes() async throws {
        await model.start()
        defer { timeline.stop() }
        let tasks = scratch.store
        model.enable(try #require(timeline.catalog["sample"]), true)
        #expect(await eventually { timeline.tabs == ["todd", "sample"] })
        model.moveTimelineTab("sample", to: "todd")
        #expect(await eventually { timeline.tabs == ["sample", "todd"] })
        // あとから有効にしたものは末尾に足す。
        model.enable(try #require(timeline.catalog["other"]), true)
        #expect(await eventually { timeline.tabs == ["sample", "todd", "other"] })
        model.moveTimelineTab("sample", to: "other")
        #expect(await eventually { timeline.tabs == ["todd", "other", "sample"] })
        // 無効にしたプラグインと非表示のTODDは、戻したときに同じ位置に出る。
        try tasks.enablePlugin("other", false)
        try tasks.updateConfiguration { $0.showToddEvents = false }
        await model.refresh()
        #expect(timeline.tabs == ["sample"])
        try tasks.enablePlugin("other", true)
        try tasks.updateConfiguration { $0.showToddEvents = true }
        await model.refresh()
        #expect(timeline.tabs == ["todd", "other", "sample"])
        #expect(try tasks.configuration().timelineTabs == ["todd", "other", "sample"])
    }

    /// 見出しはタイトルバーの帯に重なる。マウスのイベントを送ってタブを動かし、
    /// ポインタがタブの上にある間は、ウィンドウを動かせないことを確かめる。
    @Test func draggingATabInTheTitleBarReordersIt() async throws {
        await model.start()
        defer { timeline.stop() }
        model.enable(try #require(timeline.catalog["sample"]), true)
        #expect(await eventually { timeline.tabs == ["todd", "sample"] })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 500), styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        defer { window.close() }
        let host = NSHostingView(rootView: TimelineView(model: model) {}.ignoresSafeArea())
        window.contentView = host
        window.orderFront(nil)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))

        /// 1回の操作は、途中で待たずに送る。待つと、並行して走るドラッグのテストのイベントが間に入り、両方が失敗する。
        func send(_ events: [(NSEvent.EventType, NSPoint)]) async throws {
            for (type, point) in events {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                )))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        func drag(_ from: NSPoint, to: NSPoint) async throws {
            let moves = (1...5).map { (NSEvent.EventType.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * Double($0) / 5, y: from.y)) }
            try await send([(.leftMouseDown, from)] + moves + [(.leftMouseUp, to)])
        }
        func click(_ point: NSPoint) async throws { try await send([(.leftMouseDown, point), (.leftMouseUp, point)]) }
        /// 見出しを左から順に押し、切り替わったタブの中心を調べる。
        func center(_ id: String) async throws -> NSPoint {
            let y = (window.contentView?.bounds.height ?? 0) - 20
            var hits: [Double] = []
            for x in stride(from: 4.0, to: 260, by: 4) {
                timeline.filter = .all
                try await click(NSPoint(x: x, y: y))
                if timeline.filter == .plugin(id) { hits.append(x) }
            }
            timeline.filter = .all
            let first = try #require(hits.first), last = try #require(hits.last)
            return NSPoint(x: (first + last) / 2, y: y)
        }

        let todd = try await center("todd"), sample = try await center("sample")
        #expect(todd.x < sample.x)
        func tracker(in view: NSView) -> WindowMoveBlocker.Tracker? {
            view as? WindowMoveBlocker.Tracker ?? view.subviews.lazy.compactMap { tracker(in: $0) }.first
        }
        let blocker = try #require(tracker(in: host))
        blocker.updateTrackingAreas()
        #expect(blocker.trackingAreas.count == 1)
        // 絵の外の余白を掴んでも、範囲に入る。
        let area = blocker.convert(blocker.bounds, to: nil)
        for tab in [todd, sample] {
            #expect(area.contains(NSPoint(x: tab.x - 12, y: tab.y)) && area.contains(NSPoint(x: tab.x + 12, y: tab.y)))
        }
        let hover = try #require(NSEvent.enterExitEvent(
            with: .mouseEntered, location: todd, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        blocker.mouseEntered(with: hover)
        #expect(!window.isMovable)
        blocker.mouseExited(with: hover)
        #expect(window.isMovable)
        try await drag(todd, to: sample)
        #expect(await eventually { timeline.tabs == ["sample", "todd"] })
        #expect(timeline.filter == .plugin("todd"))
        try await Task.sleep(for: .milliseconds(200))
        // 左へ戻す。
        try await drag(try await center("todd"), to: try await center("sample"))
        #expect(await eventually { timeline.tabs == ["todd", "sample"] })
        // 動かさずに押して離せば、切り替えになる。
        try await click(todd)
        #expect(await eventually { timeline.filter == .plugin("todd") })
        try await click(sample)
        #expect(await eventually { timeline.filter == .plugin("sample") })
    }

    @Test func fetchesAfterThePluginIsEnabled() async throws {
        let first = try await startWithEntries()
        defer { timeline.stop() }
        #expect(timeline.statuses["sample"]?.error == nil)

        timeline.toggleFavorite(first)
        #expect(await eventually { entry("a")?.isFavorite == true })
        timeline.filter = .favorites
        #expect(timeline.visible.map(\.externalId) == ["a"])

        // 設定がほかから変わっても、確認を挟まずに使う。
        timeline.filter = .plugin("sample")
        try scratch.store.updateConfiguration { $0.plugins["sample"]?.settings = ["query": "x"] }
        await model.refresh()
        #expect(timeline.filter == .plugin("sample") && timeline.enabledPlugins.count == 1)
        // ほかのMacで無効にすると、取得を止め、すべての表示に戻る。
        try scratch.store.enablePlugin("sample", false)
        await model.refresh()
        #expect(timeline.filter == .all && timeline.disabledPlugins.count == 2)
        #expect(timeline.visible.count == 2)
    }

    @Test func closedErrorsStayClosedUntilTheOwnerRetries() async throws {
        _ = try await startWithEntries()
        defer { timeline.stop() }
        let plugin = try #require(timeline.catalog["sample"])
        let run = plugin.executable
        let working = try String(contentsOf: run, encoding: .utf8)
        func replace(_ script: String) throws {
            try script.write(to: run, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path)
        }
        try replace("#!/bin/sh\necho 失敗 >&2; exit 1\n")
        timeline.refresh()
        #expect(await eventually { timeline.error(of: plugin) == "失敗" && !timeline.isRefreshing })
        timeline.dismissError(of: plugin)
        #expect(timeline.error(of: plugin) == nil)
        // 自動の取得が同じ理由で失敗しても、閉じたままにする。
        _ = try? timeline.store.fetch(plugin, nil, environment: ["PATH": "/usr/bin:/bin"], force: true)
        await timeline.reload()
        #expect(timeline.statuses["sample"]?.failures == 2 && timeline.error(of: plugin) == nil)
        timeline.refresh()
        #expect(await eventually { timeline.statuses["sample"]?.failures == 3 && timeline.error(of: plugin) == "失敗" })
        #expect(await eventually { !timeline.isRefreshing })
        try replace(working)
        timeline.refresh()
        #expect(await eventually { timeline.statuses["sample"]?.error == nil && timeline.fetching.isEmpty })
    }

    /// 2つのプラグインを有効にし、実行されるたびに `runs` に1行書くスクリプトに替える。
    private func startWithTwoPlugins(_ body: String = "echo 失敗 >&2; exit 1") async throws -> (sample: Plugin, other: Plugin) {
        await model.start()
        let plugins = (try #require(timeline.catalog["sample"]), try #require(timeline.catalog["other"]))
        model.enable(plugins.0, true)
        model.enable(plugins.1, true)
        #expect(await eventually { timeline.statuses["sample"]?.attemptedAt != nil && timeline.statuses["other"]?.attemptedAt != nil && timeline.fetching.isEmpty })
        for plugin in [plugins.0, plugins.1] {
            try "#!/bin/sh\necho x >> '\(plugin.folder.path)/runs'\n\(body)\n".write(to: plugin.executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: plugin.executable.path)
        }
        return plugins
    }

    private func runs(_ plugin: Plugin) -> Int {
        ((try? String(contentsOf: plugin.folder.appending(path: "runs"), encoding: .utf8)) ?? "").count { $0 == "\n" }
    }

    @Test func refreshesOnlyTheVisibleTab() async throws {
        let (sample, other) = try await startWithTwoPlugins()
        defer { timeline.stop() }
        func refresh(_ filter: TimelineFilter) async {
            timeline.filter = filter
            timeline.refresh()
            #expect(timeline.isRefreshing)
            #expect(await eventually { !timeline.isRefreshing })
        }
        await refresh(.all)
        #expect(runs(sample) == 1 && runs(other) == 1)
        #expect(timeline.error(of: sample) == "失敗" && timeline.error(of: other) == "失敗")

        // 閉じたエラーは、更新したプラグインの分だけまた表示する。
        timeline.dismissError(of: sample)
        timeline.dismissError(of: other)
        await refresh(.plugin("sample"))
        #expect(runs(sample) == 2 && runs(other) == 1)
        #expect(timeline.error(of: sample) == "失敗" && timeline.error(of: other) == nil)

        await refresh(.favorites)
        #expect(runs(sample) == 3 && runs(other) == 2)

        // TODDのタブでは、タスクのLogsだけを読み直す。
        let task = try scratch.store.add(title: "調査")
        try scratch.store.addLog(task.id, from: "TODD", "再開")
        await refresh(.plugin("todd"))
        #expect(timeline.visible.contains { $0.summary == "再開" })
        #expect(runs(sample) == 3 && runs(other) == 2)
    }

    @Test func waitsForTheRunningFetchInsteadOfFetchingTwice() async throws {
        let (sample, other) = try await startWithTwoPlugins("while [ ! -e \"$(dirname \"$0\")/go\" ]; do sleep 0.05; done; echo 失敗 >&2; exit 1")
        defer { timeline.stop() }
        // ほかのタブで始めた取得も、自動の取得と同じ扱いになる。
        timeline.refresh()
        #expect(await eventually { runs(sample) == 1 && runs(other) == 1 })
        timeline.filter = .plugin("sample")
        #expect(!timeline.isRefreshing && timeline.fetching == ["sample", "other"])
        timeline.refresh()
        timeline.refresh()
        try await Task.sleep(for: .milliseconds(700))
        #expect(timeline.isRefreshing && runs(sample) == 1)
        // 自分の対象が終われば、ほかのプラグインを待たずに閉じる。
        try Data().write(to: sample.folder.appending(path: "go"))
        #expect(await eventually { !timeline.isRefreshing })
        #expect(runs(sample) == 1 && timeline.fetching == ["other"])
        timeline.filter = .all
        #expect(timeline.isRefreshing)
        try Data().write(to: other.folder.appending(path: "go"))
        #expect(await eventually { !timeline.isRefreshing && timeline.fetching.isEmpty })
        #expect(runs(other) == 1)
    }

    @Test func pullingPastTheThresholdAndReleasingRefreshes() {
        let view = TimelineScrollView()
        var count = 0
        view.refresh = { count += 1 }
        func pull(_ deltas: [CGFloat], from position: CGFloat = 0, end: NSEvent.Phase = .ended) {
            view.track(.began, delta: 0, position: position)
            for delta in deltas { view.track(.changed, delta: delta, position: position) }
            view.track(end, delta: 0, position: position)
            #expect(view.pull.distance == 0)
        }
        let far = Pull.threshold
        pull([far - 1])
        #expect(count == 0)
        // どれだけ引き下げたあとでも、戻せば取り消せる。
        pull([far * 5, -far / 2])
        #expect(count == 0)
        pull([far], end: .cancelled)
        #expect(count == 0)
        // 先頭に届くまでの動きと、慣性は数えない。
        pull([far + 99], from: 100)
        #expect(count == 0)
        view.track(.began, delta: 0, position: 0)
        view.track([], delta: far * 2, position: 0)
        view.track(.ended, delta: 0, position: 0)
        #expect(count == 0)
        pull([far / 2, far / 2])
        #expect(count == 1)
        view.isRefreshing = true
        pull([far * 2])
        view.isRefreshing = false
        view.canRefresh = false
        pull([far * 2])
        #expect(count == 1)
    }

    /// トラックパッドと同じイベントを流し、項目のないタブでも、本物の一覧の動きで始まることを確かめる。
    @Test func pullingAnEmptyListWithTheTrackpadRefreshes() async throws {
        let (sample, _) = try await startWithTwoPlugins("sleep 0.3; exit 1")
        defer { timeline.stop() }
        timeline.filter = .favorites
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: TimelineView(model: model) {})
        window.orderFront(nil)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let content = try #require(window.contentView)
        // 空の案内に隠れず、表がイベントを受け取る。
        let hit = try #require(content.hitTest(NSPoint(x: 160, y: 250)))
        let view = try #require(hit as? TimelineScrollView ?? hit.enclosingScrollView as? TimelineScrollView)

        func scroll(_ phase: Int64, _ delta: Int32) async throws {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            hit.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            try await Task.sleep(for: .milliseconds(10))
        }
        func pull(_ count: Int) async throws {
            try await scroll(1, 0)
            for _ in 0..<count { try await scroll(2, 20) }
        }
        try await pull(3)
        try await scroll(4, 0)
        #expect(!timeline.isRefreshing)
        try await Task.sleep(for: .milliseconds(500))
        try await pull(10)
        #expect(view.pull.isReady)
        try await scroll(4, 0)
        #expect(timeline.isRefreshing && view.pull.distance == 0)
        #expect(await eventually { view.contentView.bounds.minY == -RefreshIndicator.height })
        #expect(await eventually { !timeline.isRefreshing && view.contentView.bounds.minY == 0 })
        #expect(runs(sample) == 1)
    }

    @Test func refreshingKeepsTheReadingPosition() {
        let coordinator = TimelineCoordinator(model: model), view = coordinator.scrollView, table = coordinator.table
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        func entries(_ range: Range<Int>) -> [TimelineEntry] {
            range.map { TimelineEntry(
                id: "\($0)", plugin: "sample", externalId: "\($0)", occurredAt: Date(), title: "件名", summary: "抜粋", author: "山田",
                url: nil, isFavorite: false, task: nil
            ) }
        }
        coordinator.update(entries(10..<40))
        view.layoutSubtreeIfNeeded()
        var top: CGFloat { view.contentView.bounds.minY }

        // 先頭では表示の分だけ下がり、項目が増えても、終われば先頭に戻る。
        view.isRefreshing = true
        #expect(top == -RefreshIndicator.height)
        table.selectRowIndexes([0], byExtendingSelection: false)
        #expect(coordinator.expanded == "10" && top == -RefreshIndicator.height)
        coordinator.update(entries(5..<40))
        #expect(top == -RefreshIndicator.height)
        view.isRefreshing = false
        #expect(top == 0)

        // 途中を読んでいるときは、同じ項目が同じ位置に残る。
        table.deselectAll(nil)
        table.scroll(NSPoint(x: 0, y: table.rect(ofRow: 10).minY + 7))
        let position = top
        view.isRefreshing = true
        #expect(top == position)
        coordinator.update(entries(3..<40))
        #expect(top == table.rect(ofRow: 12).minY + 7)
        view.isRefreshing = false
        #expect(top == table.rect(ofRow: 12).minY + 7)
    }

    @Test func dropsCreateTasksOrAddLinks() async throws {
        let first = try await startWithEntries()
        defer { timeline.stop() }
        let outline = OutlineCoordinator(model: model)
        outline.drop(first, on: nil)
        #expect(model.newTask?.entry == first)

        model.addTask(title: "", parent: nil, from: first)
        #expect(await eventually { model.selectedTask?.title == "設計レビューのお願い" && entry("a")?.task != nil })
        let task = try #require(model.selectedTask)
        #expect(entry("a")?.task == task.id)
        #expect(try scratch.store.body(of: task.id).referenceLinks.map(\.url?.absoluteString) == ["https://example.com/a"])

        let other = try scratch.store.add(title: "ほかのタスク")
        await model.refresh()
        outline.drop(first, on: other)
        #expect(await eventually { (try? scratch.store.body(of: other.id).referenceLinks.count) == 1 })
    }

    @Test func showsRowsAndPutsLinksOnThePasteboard() async throws {
        let first = try await startWithEntries()
        defer { timeline.stop() }
        let coordinator = TimelineCoordinator(model: model)
        coordinator.update([first])
        let cell = try #require(coordinator.tableView(coordinator.table, viewFor: nil, row: 0) as? TimelineCell)
        #expect(cell.title.stringValue == "設計レビューのお願い" && cell.detail.stringValue.hasPrefix("山田 ・ "))
        let item = try #require(coordinator.tableView(coordinator.table, pasteboardWriterForRow: 0) as? NSPasteboardItem)
        #expect(item.string(forType: .toddTimeline) == first.id)
        #expect(item.string(forType: .string) == "[設計レビューのお願い](https://example.com/a)")
    }

    /// 同梱のプラグインを、実行ファイルだけ見本に替えて読み込む。
    private func bundled(_ id: String) throws -> Plugin {
        let source = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Plugins/\(id)")
        let folder = scratch.store.paths.plugins.appending(path: id)
        try FileManager.default.copyItem(at: source, to: folder)
        try FileManager.default.copyItem(at: scratch.store.paths.plugins.appending(path: "sample/run"), to: folder.appending(path: "\(id)-plugin"))
        return try Plugin(folder: folder)
    }

    /// ロゴは、配色の色で塗らずに黒か白で見せる。選択中の行では、文字の明るさに合わせる。
    @Test(arguments: ["github", "gmail"]) func showsLogosInBlackOrWhite(id: String) throws {
        let plugin = try bundled(id)
        let entry = TimelineEntry(
            id: "1", plugin: id, externalId: "1", occurredAt: Date(), title: "件名", summary: "抜粋", author: "octocat",
            url: nil, isFavorite: false, task: nil
        )
        for (name, isDark, isSelected) in [(NSAppearance.Name.aqua, false, false), (.darkAqua, true, false), (.aqua, false, true), (.darkAqua, true, true)] {
            let cell = TimelineCell()
            cell.appearance = NSAppearance(named: name)
            cell.appearanceConfiguration.theme = isDark ? .mocha : .latte
            cell.show(entry, isExpanded: false)
            cell.configure(entry, plugin: plugin) {}
            cell.backgroundStyle = isSelected ? .emphasized : .normal
            cell.frame = NSRect(x: 0, y: 0, width: 280, height: 62)
            cell.layoutSubtreeIfNeeded()
            let icon = cell.icon
            #expect(icon.image?.size == NSSize(width: 16, height: 16))
            let bitmap = try #require(icon.bitmapImageRepForCachingDisplay(in: icon.bounds))
            icon.cacheDisplay(in: icon.bounds, to: bitmap)
            let pixels = (0..<bitmap.pixelsHigh).flatMap { y in (0..<bitmap.pixelsWide).compactMap { bitmap.colorAt(x: $0, y: y) } }
                .filter { $0.alphaComponent > 0.95 }.compactMap { $0.usingColorSpace(.sRGB) }
            #expect(pixels.count > 50)
            // 選択中の行の文字は、latteでは明るく、mochaでは暗い。
            let isWhite = isDark != isSelected
            #expect(pixels.allSatisfy { isWhite ? $0.redComponent > 0.95 : $0.redComponent < 0.05 })
            if let path = ProcessInfo.processInfo.environment["LOGO_SNAPSHOT"] {
                let whole = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
                cell.cacheDisplay(in: cell.bounds, to: whole)
                try whole.representation(using: .png, properties: [:])?.write(to: URL(filePath: "\(path)-\(id)-\(isDark ? "dark" : "light")\(isSelected ? "-selected" : "").png"))
            }
        }
    }

    @Test func selectingARowShowsItsDetails() async throws {
        _ = try await startWithEntries()
        defer { timeline.stop() }
        let summary = String(repeating: "来週のリリースに向けて、設計の内容を確認してください。", count: 6) + "\n2段落目"
        let entries = (0..<30).map { index in
            TimelineEntry(
                id: "\(index)", plugin: "sample", externalId: "\(index)", occurredAt: Date(), title: "設計レビューのお願いと、当日の進め方についての相談 \(index)",
                summary: summary, author: "山田 太郎", url: nil, isFavorite: false, task: nil
            )
        }
        let coordinator = TimelineCoordinator(model: model), table = coordinator.table
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = coordinator.scrollView
        coordinator.update(entries)
        table.layoutSubtreeIfNeeded()
        let closed = table.rect(ofRow: 1).height

        table.selectRowIndexes([1], byExtendingSelection: false)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(coordinator.expanded == "1" && table.rect(ofRow: 1).height > closed * 2)
        let cell = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? TimelineCell)
        #expect(cell.summary.stringValue == summary && cell.summary.convert(cell.summary.bounds, to: cell).maxY <= cell.bounds.maxY)

        // 別の項目を選ぶと前の項目は閉じ、新しい項目が届いても広げたままにする。
        table.selectRowIndexes([2], byExtendingSelection: false)
        #expect(table.rect(ofRow: 1).height == closed && table.rect(ofRow: 2).height > closed)
        coordinator.update(Array(entries.dropFirst()))
        #expect(coordinator.expanded == "2" && table.selectedRow == 1 && table.rect(ofRow: 1).height > closed)

        // 本物のクリックでは、マウスを離したときに選択の通知、クリックの通知の順に届く。
        // イベントを流すとテストの実行基盤が途中で終わるので、同じ順番で呼ぶ。
        func click(_ row: Int) {
            table.trackMouse {
                table.selectRowIndexes([row], byExtendingSelection: false)
                coordinator.click(table.selectedRow == row ? (row + 1).description : nil)
            }
        }
        // もう一度クリックすると閉じ、閉じた項目をクリックするとまた広がる。
        click(1)
        #expect(coordinator.expanded == nil && table.selectedRow == -1 && table.rect(ofRow: 1).height == closed)
        click(1)
        #expect(coordinator.expanded == "2" && table.selectedRow == 1 && table.rect(ofRow: 1).height > closed)
        click(3)
        #expect(coordinator.expanded == "4" && table.selectedRow == 3 && table.rect(ofRow: 1).height == closed)
        click(3)
        #expect(coordinator.expanded == nil && table.selectedRow == -1)
    }

    @Test func dropsOnlyTheSourceAndIdIntoChat() async throws {
        let first = try await startWithEntries()
        timeline.stop()
        // チャットに落としたときは、取得元とIDだけを入れる。
        #expect(model.chat.timelineReference(first.id) == "見本のタイムライン項目 \(first.id)")
        #expect(model.chat.timelineReference("ない\n") == nil)
    }
}
