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
            chat: ChatController(paths: paths, loadEnvironment: { [:] }),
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

    @Test func tellsTheAgentWhereToReadInsteadOfPastingTheMail() async throws {
        let first = try await startWithEntries()
        timeline.stop()
        let request = AppModel.request(for: first, "返信案も")
        #expect(request.hasPrefix("返信案も\n") && request.contains("todd timeline show \(first.id)"))
        #expect(!request.contains(first.title))
    }
}
