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
        #expect(try scratch.store.body(of: task.id).referenceLinks.map(\.url.absoluteString) == ["https://example.com/a"])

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

    /// 多色のロゴは、元の色のまま見せる。
    @Test func showsColoredLogosAsTheyAre() throws {
        let logo = try #require(PluginIcon.logo(of: bundled("gmail")))
        #expect(!logo.isTemplate && logo.size == NSSize(width: 16, height: 16))
        let view = NSImageView(image: logo)
        view.contentTintColor = .black
        view.frame = NSRect(x: 0, y: 0, width: 16, height: 16)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // 左下は青、右下は緑
        let y = bitmap.pixelsHigh * 3 / 4
        let left = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 8, y: y)?.usingColorSpace(.sRGB))
        let right = try #require(bitmap.colorAt(x: bitmap.pixelsWide * 7 / 8, y: y)?.usingColorSpace(.sRGB))
        #expect(left.blueComponent > 0.8 && left.redComponent < 0.5)
        #expect(right.greenComponent > 0.5 && right.redComponent < 0.4)
    }

    /// 1色のロゴは、配色の色で塗らずに黒か白で見せる。
    @Test func showsLogosInBlackOrWhite() throws {
        let plugin = try bundled("github")
        let entry = TimelineEntry(
            id: "1", plugin: "github", externalId: "1", occurredAt: Date(), title: "件名", summary: "抜粋", author: "octocat",
            url: nil, isFavorite: false, task: nil
        )
        for (name, isDark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
            let cell = TimelineCell()
            cell.appearance = NSAppearance(named: name)
            cell.appearanceConfiguration.theme = isDark ? .mocha : .latte
            cell.show(entry, isExpanded: false)
            cell.configure(entry, plugin: plugin) {}
            cell.frame = NSRect(x: 0, y: 0, width: 280, height: 62)
            cell.layoutSubtreeIfNeeded()
            let icon = cell.icon
            #expect(icon.image?.isTemplate == true && icon.image?.size == NSSize(width: 16, height: 16))
            let bitmap = try #require(icon.bitmapImageRepForCachingDisplay(in: icon.bounds))
            icon.cacheDisplay(in: icon.bounds, to: bitmap)
            let pixels = (0..<bitmap.pixelsHigh).flatMap { y in (0..<bitmap.pixelsWide).compactMap { bitmap.colorAt(x: $0, y: y) } }
                .filter { $0.alphaComponent > 0.95 }.compactMap { $0.usingColorSpace(.sRGB) }
            #expect(pixels.count > 50)
            #expect(pixels.allSatisfy { isDark ? $0.redComponent > 0.95 : $0.redComponent < 0.05 })
            if let path = ProcessInfo.processInfo.environment["LOGO_SNAPSHOT"] {
                let whole = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
                cell.cacheDisplay(in: cell.bounds, to: whole)
                try whole.representation(using: .png, properties: [:])?.write(to: URL(filePath: "\(path)-\(isDark ? "dark" : "light").png"))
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
