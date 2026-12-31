import AppKit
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
        let folder = paths.plugins.appending(path: "sample", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
            id: sample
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
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            chat: ChatController(tasks: scratch.store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: paths, loadEnvironment: { ["PATH": "/usr/bin:/bin"] })
        )
    }

    private func entry(_ id: String) -> TimelineEntry? { timeline.entries.first { $0.externalId == id } }

    private func startWithEntries() async throws -> TimelineEntry {
        await model.start()
        #expect(timeline.enabledPlugins.isEmpty && timeline.entries.isEmpty)
        let plugin = try #require(timeline.catalog["sample"])
        timeline.approve(plugin, timeline.configuration(of: plugin))
        #expect(await eventually { timeline.entries.count == 2 && timeline.fetching.isEmpty })
        return try #require(entry("a"))
    }

    @Test func dropsTaskEventIntoChatWithoutSending() async throws {
        try scratch.store.add(title: "調査")
        await model.refresh()
        let event = try #require(timeline.visible.first)
        let terminal = ChatTerminal(
            executable: "/bin/cat", arguments: [], environment: [:], folder: scratch.store.paths.dataRoot,
            openLink: { _ in }, reference: model.chat.timelineReference, typed: {}, resized: { _ in }, ended: {}
        )
        defer { terminal.close() }
        let view = terminal.view
        let drag = FakeDrag(files: [], at: .zero, in: view)
        drag.draggingPasteboard.setString(event.id, forType: .toddTimeline)
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.performDragOperation(drag))
        // loginの起動メッセージを除く。改行を送るとcatが同じ文字列をもう一度出力する。
        let input = "TODDのタイムライン項目 \(event.id)"
        #expect(await eventually { view.screenText()?.contains(input) == true })
        view.insertText("続き", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(await eventually { view.screenText()?.contains(input + " 続き") == true })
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

        let outline = OutlineCoordinator(model: model, defaults: scratch.defaults)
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

    @Test func fetchesAfterThePluginIsEnabled() async throws {
        let first = try await startWithEntries()
        defer { timeline.stop() }
        #expect(timeline.statuses["sample"]?.error == nil)

        timeline.toggleFavorite(first)
        #expect(await eventually { entry("a")?.isFavorite == true })
        timeline.filter = .favorites
        #expect(timeline.visible.map(\.externalId) == ["a"])

        // 選んでいたプラグインの設定がほかから変わると取得を止め、すべての表示に戻る。
        timeline.filter = .plugin("sample")
        try scratch.store.updateConfiguration { $0.plugins["sample"] = PluginConfiguration(settings: ["query": "x"]) }
        await model.refresh()
        #expect(timeline.filter == .all && timeline.enabledPlugins.isEmpty && timeline.changedPlugins.count == 1)
        // 見せたあとで設定が変わったら、承認しても再開しない。
        let plugin = try #require(timeline.catalog["sample"])
        let shown = timeline.configuration(of: plugin)
        try scratch.store.updateConfiguration { $0.plugins["sample"] = PluginConfiguration(settings: ["query": "y"]) }
        await model.refresh()
        timeline.approve(plugin, shown)
        #expect(timeline.changedPlugins.count == 1 && timeline.enabledPlugins.isEmpty)
        timeline.disable(plugin)
        #expect(timeline.disabledPlugins.count == 1)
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
        timeline.fetchNow()
        #expect(await eventually { timeline.error(of: plugin) == "失敗" && timeline.fetching.isEmpty })
        timeline.dismissError(of: plugin)
        #expect(timeline.error(of: plugin) == nil)
        // 自動の取得が同じ理由で失敗しても、閉じたままにする。
        _ = try? timeline.store.fetch(plugin, nil, environment: ["PATH": "/usr/bin:/bin"], force: true)
        await timeline.reload()
        #expect(timeline.statuses["sample"]?.failures == 2 && timeline.error(of: plugin) == nil)
        timeline.fetchNow()
        #expect(await eventually { timeline.statuses["sample"]?.failures == 3 && timeline.error(of: plugin) == "失敗" })
        #expect(await eventually { timeline.fetching.isEmpty })
        try replace(working)
        timeline.fetchNow()
        #expect(await eventually { timeline.statuses["sample"]?.error == nil && timeline.fetching.isEmpty })
    }

    @Test func dropsCreateTasksOrAddLinks() async throws {
        let first = try await startWithEntries()
        defer { timeline.stop() }
        let outline = OutlineCoordinator(model: model, defaults: scratch.defaults)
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

    @Test func tellsTheAgentWhereToReadInsteadOfPastingTheMail() async throws {
        let first = try await startWithEntries()
        timeline.stop()
        let request = AppModel.request(for: timeline.reference(to: first), first.id, "返信案も")
        #expect(request.hasPrefix("返信案も\n") && request.contains("todd timeline show \(first.id)"))
        #expect(!request.contains(first.title) && request.contains("見本のタイムライン項目 \(first.id)"))
        // チャットに落としたときも、取得元とIDだけを入れる。
        #expect(model.chat.timelineReference(first.id) == "見本のタイムライン項目 \(first.id)")
        #expect(model.chat.timelineReference("ない\n") == nil)
    }
}
