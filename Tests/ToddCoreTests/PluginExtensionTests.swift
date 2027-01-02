import Foundation
import Testing
@testable import ToddCore

@Suite struct PluginExtensionTests {
    let root = URL.temporaryDirectory.appending(path: "todd-extensions-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let paths: ToddPaths
    let tasks: TaskStore
    private let environment = ["PATH": "/usr/bin:/bin"]

    init() throws {
        paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local"))
        tasks = try TaskStore(paths: paths)
        try tasks.prepare()
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// 要求を `log` に残してから、シェルスクリプトで応答するプラグインを置く。
    @discardableResult
    private func plugin(_ manifest: String, script: String = "echo '{}'", id: String = "sample", enabled: Bool = true) throws -> Plugin {
        let folder = paths.plugins.appending(path: id, directoryHint: .isDirectory)
        try write("#!/bin/sh\nrequest=$(cat); printf '%s\\n' \"$request\" >> '\(root.path)/\(id).log'\n" + script, to: folder.appending(path: "run"))
        try write("""
            id: \(id)
            name: 見本\(id)
            version: 0.1.0
            protocolVersion: 1
            icon: ticket
            executable: ./run
            fetch: false
            \(manifest)
            """, to: folder.appending(path: "plugin.yaml"))
        if enabled { try tasks.enablePlugin(id, true) }
        return try Plugin(folder: folder)
    }

    private func requests(_ id: String = "sample") -> String { (try? String(contentsOf: root.appending(path: "\(id).log"), encoding: .utf8)) ?? "" }

    private var host: PluginHost { PluginHost(tasks: tasks, catalog: PluginCatalog(folders: [paths.plugins]), environment: environment) }

    private func file(_ id: String) throws -> String { try String(contentsOf: paths.taskFile(id), encoding: .utf8) }

    @Test(arguments: [
        "frontmatter: [github]", "frontmatter: [Jira]", "frontmatter: [jira, jira]",
        "actions: [{id: a, label: A, target: task, when: jira}]",
        "actions: [{id: a, label: A, target: task}, {id: a, label: B, target: note}]",
        "actions: [{id: a, label: A, target: task, inputs: [{key: x, label: X, type: choice}]}]",
        "actions: [{id: a, label: A, target: task, inputs: [{key: x, label: X, type: string, dynamic: true}]}]",
        "settings: [{key: x, label: X, type: choice, dynamic: true}]",
        "completion: {label: 完了, when: jira}",
        "events: [unknown]",
        "actions: [{id: a, label: A, target: task, open: jira.url}]",
        "frontmatter: [jira]\nactions: [{id: a, label: A, target: daily, open: jira.url}]",
        "frontmatter: [jira]\nactions: [{id: a, label: A, target: task, open: 'jira..url'}]",
        "actions: [{id: a, label: A, target: task, inputs: [{key: x, label: X, type: boolean, required: true}]}]",
        "settings: [{key: x, label: X, type: text}]",
        "chat: {commands: ['acli *']}",
        "chat: {commands: ['acli:*']}",
        "chat: {commands: ['bash']}",
        "chat: {commands: ['todd plugin']}",
        "chat: {commands: ['acli  jira']}",
        "chat: {commands: ['/bin/ls']}",
        "chat: {commands: [jq]}",
        "chat: {commands: ['python3.12 script']}",
        "chat: {commands: ['npx something']}",
        "chat: {commands: ['python-3 script']}",
        "chat: {commands: ['xcrun swift']}",
        "chat: {commands: ['git bisect']}",
    ])
    func rejectsInvalidDeclarations(_ manifest: String) {
        #expect(throws: ToddError.self) { try plugin(manifest, enabled: false) }
    }

    @Test func refusesKeysUsedByAnotherPlugin() throws {
        try plugin("frontmatter: [jira]", id: "first")
        try plugin("frontmatter: [jira]", id: "second")
        let catalog = PluginCatalog(folders: [paths.plugins])
        #expect(catalog.plugins.map(\.id) == ["first"])
        #expect(catalog.problems.first?.message.contains("jira") == true)
    }

    @Test func writesOnlyDeclaredKeysLinksAndLogs() throws {
        let plugin = try plugin("""
            frontmatter: [jira]
            actions: [{id: create, label: 作る, target: task, unless: jira, inputs: [{key: project, label: P, type: choice, dynamic: true}]}]
            """, script: """
            case "$request" in
            *'"method":"choices"'*) echo '{"choices":{"project":["APP",{"value":"OPS","label":"運用"}]}}' ;;
            *) cat <<'JSON'
            {"frontmatter":{"jira":{"key":"APP-1","number":"007","open":true},"title":"書き換え"},"links":[{"url":"https://example.com/APP-1","title":"課題"},{"url":"javascript:x"}],"logs":["作った\\n2行目"],"message":"できた","url":"file:///etc/passwd"}
            JSON
            ;;
            esac
            """)
        var body = TaskBody.template
        try body.setSection(.goal, to: "目的")
        let id = try tasks.add(title: "元の題", body: body).id
        // 知らない項目は残す。
        try write(try file(id).replacing("type: other\n", with: "type: other\nowner_note: 残す\n"), to: paths.taskFile(id))
        let action = try #require(plugin.manifest.actions?.first)
        let context = try host.context(task: id, note: nil)
        #expect(throws: ToddError.self) { try host.run(plugin, action, context, inputs: ["project": "ZZZ"]) }
        #expect(throws: ToddError.self) { try host.run(plugin, action, context, inputs: ["unknown": "1"]) }
        let outcome = try host.run(plugin, action, context, inputs: ["project": "OPS"])
        #expect(outcome == PluginOutcome(message: "できた", url: nil))
        #expect(requests().contains(#""inputs":{"project":"OPS"}"#) && requests().contains("目的"))

        let saved = try file(id)
        #expect(saved.contains("owner_note: 残す") && saved.contains("title: 元の題"))
        #expect(saved.contains("number: \"007\"") && saved.contains("open: true"))
        let content = try tasks.body(of: id)
        #expect(content.referenceLinks.map(\.title) == ["課題"])
        #expect(content.logs.contains { $0.from == "見本sample" && $0.detail == "作った 2行目" })
        #expect(content.logs.contains { $0.detail.contains("宣言していないキー") })
        #expect(try tasks.pluginTask(id).data["jira"] == .object(["key": .string("APP-1"), "number": .string("007"), "open": .boolean(true)]))
        // 課題を作ったあとは、ボタンを出さない。
        #expect(PluginHost.actions(.task, data: try tasks.data(of: id), in: [plugin]).isEmpty)
    }

    @Test func dailyActionsDoNotWriteTasks() throws {
        let plugin = try plugin("actions: [{id: share, label: 共有, target: daily}]", script: #"echo '{"url":"https://example.com/d","logs":["x"]}'"#)
        let action = try #require(plugin.manifest.actions?.first)
        let outcome = try host.run(plugin, action, PluginContext(daily: .init(date: LocalDate("2027-01-01")!, text: "今日")), inputs: [:])
        #expect(outcome.url == "https://example.com/d")
        #expect(requests().contains("今日"))
    }

    @Test func disabledPluginsDoNotRun() throws {
        let plugin = try plugin("actions: [{id: share, label: 共有, target: daily}]", enabled: false)
        #expect(throws: ToddError.self) { try host.run(plugin, plugin.manifest.actions![0], PluginContext(), inputs: [:]) }
        #expect(requests().isEmpty)
    }

    @Test func completionStopsOrContinuesOnFailure() throws {
        try plugin("completion: {label: 続ける, onFailure: continue}", script: "echo だめ >&2; exit 1", id: "soft")
        try plugin("completion: {label: 止める, onFailure: stop}", script: "echo 無理 >&2; exit 1", id: "hard")
        let id = try tasks.add(title: "a").id
        #expect(throws: ToddError.self) { try host.complete([id], plugins: ["soft", "hard"]) }
        // 止めるものを先に動かすので、続けるものは動かない。
        #expect(requests("soft").isEmpty)
        let warnings = try host.complete([id], plugins: ["soft"])
        #expect(warnings.count == 1 && warnings[0].contains("だめ"))
        #expect(try tasks.body(of: id).logs.contains { $0.detail.contains("だめ") })
        let stopped = ChatRuntime.completeWithoutAgents(id, includingSubtasks: false, plugins: ["missing"], tasks: tasks, environment: environment)
        #expect(!stopped.isDone && stopped.failure != nil)
        #expect(try tasks.snapshot()[id]?.isDone == false)
    }

    @Test func notifiesDeclaredEventsLater() throws {
        try plugin("""
            frontmatter: [jira]
            events: [created, moved, done, reopened, deleted, waiting]
            """, script: #"echo '{"logs":["受けた"]}'"#)
        try plugin("frontmatter: [other]\nevents: [started]", id: "quiet")
        try plugin("events: [created]", id: "off", enabled: false)
        let id = try tasks.add(title: "a").id
        // 操作では動かさず、記録だけする。
        #expect(requests().isEmpty)
        try tasks.setWaiting(id, .owner)
        try tasks.move(id, to: .group(.builtIn(.later)))
        try tasks.complete(id)
        try tasks.reopen(id)
        try tasks.addLog(id, from: "x", "知らせない")
        try tasks.delete(id)
        try host.deliverEvents()
        let types = requests().split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]).flatMap { ($0["event"] as? [String: Any])?["type"] as? String }
        }
        #expect(types == ["created", "waiting", "moved", "done", "reopened", "deleted"])
        #expect(requests("quiet").isEmpty && requests("off").isEmpty)
        #expect(try !PluginRecords(paths: paths).hasPendingEvents())
    }

    @Test func recordsNotificationFailuresWithoutRetrying() throws {
        try plugin("events: [created]", script: "echo 接続できない >&2; exit 1")
        let id = try tasks.add(title: "a").id
        try host.deliverEvents()
        try host.deliverEvents()
        #expect(requests().split(separator: "\n").count == 1)
        #expect(try tasks.body(of: id).logs.contains { $0.detail.contains("接続できない") })
        #expect(try PluginRecords(paths: paths).failure(of: "sample")?.message.contains("接続できない") == true)
    }

    @Test func cachesViewsAndKeepsThemOnFailure() throws {
        let response = root.appending(path: "response")
        let plugin = try plugin("frontmatter: [jira]\nview: {when: jira, refresh: [interval]}", script: "cat '\(response.path)'")
        let id = try tasks.add(title: "a").id, other = try tasks.add(title: "b").id
        try write(try file(id).replacing("type: other\n", with: "type: other\njira: APP-1\nsecret: 渡さない\n"), to: paths.taskFile(id))
        try write(#"{"tasks":[{"id":"\#(id)","badge":"APP-1","rows":[{"label":"状態","text":"open","url":"ftp://x"}]}]}"#, to: response)
        try host.refreshDueViews()
        #expect(requests().contains(id) && !requests().contains(other) && !requests().contains("渡さない"))
        let records = try PluginRecords(paths: paths)
        #expect(try records.views().map(\.display) == [PluginDisplay(badge: "APP-1", rows: [.init(label: "状態", text: "open", url: nil)])])
        // 間隔が過ぎるまでは、もう一度取得しない。
        try host.refreshDueViews()
        #expect(requests().split(separator: "\n").count == 1)
        try write("こわれた", to: response)
        try host.refreshView(plugin, tasks: [id])
        let view = try #require(try records.views().first)
        #expect(view.display.badge == "APP-1" && view.error != nil)
    }

    @Test func opensURLsInDeclaredKeysWithoutRunning() throws {
        let plugin = try plugin("frontmatter: [jira]\nactions: [{id: open, label: 開く, target: task, open: jira.url}]")
        let id = try tasks.add(title: "a").id
        func shown() throws -> Int { PluginHost.actions(.task, data: try tasks.data(of: id), in: [plugin]).count }
        func setData(_ yaml: String) throws {
            try write(try file(id).replacing(/jira:.*\n/, with: "").replacing("type: other\n", with: "type: other\n\(yaml)\n"), to: paths.taskFile(id))
        }
        #expect(try shown() == 0)
        try setData("jira: {url: 'file:///etc/passwd'}")
        #expect(try shown() == 0)
        try setData("jira: {url: 'https://example.com/APP-1'}")
        #expect(try shown() == 1)
        let outcome = try host.run(plugin, plugin.manifest.actions![0], try host.context(task: id, note: nil), inputs: [:])
        #expect(outcome == PluginOutcome(url: "https://example.com/APP-1"))
        #expect(requests().isEmpty)
    }

    @Test func requiresInputsAndReturnsPrompts() throws {
        let plugin = try plugin("""
            actions:
              - {id: ask, label: 聞く, target: task, inputs: [{key: prompt, label: 依頼, type: text, required: true}]}
              - {id: day, label: 日, target: daily}
            chat: {commands: [acli jira]}
            """, script: #"printf '%s' '{"prompt":"調べて\n報告して\u001b"}'"#)
        #expect(plugin.extensionSummary.contains { $0.contains("acli jira") })
        let id = try tasks.add(title: "a").id
        let context = try host.context(task: id, note: nil)
        let ask = plugin.manifest.actions![0]
        #expect(throws: ToddError.self) { try host.run(plugin, ask, context, inputs: [:]) }
        #expect(throws: ToddError.self) { try host.run(plugin, ask, context, inputs: ["prompt": " \n "]) }
        #expect(requests().isEmpty)
        #expect(try host.run(plugin, ask, context, inputs: ["prompt": "1\n2"]).prompt == "調べて\n報告して")
        let daily = PluginContext(daily: .init(date: LocalDate("2027-01-01")!, text: ""))
        #expect(try host.run(plugin, plugin.manifest.actions![1], daily, inputs: [:]).prompt == nil)
    }

    @Test func viewWritesOnlyChangedDeclaredKeys() throws {
        let response = root.appending(path: "response")
        let plugin = try plugin("frontmatter: [jira]\nview: {}", script: "cat '\(response.path)'")
        let id = try tasks.add(title: "a").id
        func respond(_ frontmatter: String) throws {
            try write(#"{"tasks":[{"id":"\#(id)","frontmatter":\#(frontmatter),"links":[{"url":"https://example.com"}],"logs":["x"]}]}"#, to: response)
            try host.refreshView(plugin, tasks: [id])
        }
        func modified() throws -> Date? { try FileManager.default.attributesOfItem(atPath: paths.taskFile(id).path)[.modificationDate] as? Date }
        try respond(#"{"jira":{"title":"新しい"},"title":"書き換え","other":1}"#)
        #expect(try tasks.data(of: id)["jira"] == .object(["title": .string("新しい")]))
        let saved = try file(id)
        #expect(saved.contains("title: a") && !saved.contains("\nother:") && !saved.contains("example.com") && !saved.contains("宣言していない"))
        let before = try modified()
        try respond(#"{"jira":{"title":"新しい"}}"#)
        try respond(#"{"other":null}"#)
        #expect(try modified() == before)
        try respond(#"{"jira":null}"#)
        #expect(try tasks.data(of: id)["jira"] == nil)
    }

    @Test func pluginChatsAllowOnlyDeclaredCommands() throws {
        let plugin = try plugin("chat: {commands: [acli jira]}")
        let id = try tasks.add(title: "a").id
        let chats = try ChatStore(paths: paths)
        let tab = try chats.startPluginChat(id, plugin: plugin.id, request: "調べて", agent: .claude)
        #expect(try chats.startPluginChat(id, plugin: plugin.id, request: "調べて", agent: .claude).id != tab.id)
        let arguments = AgentCommand(tab, cli: "todd", paths: paths, plugin: plugin, otherPlugins: ["other"]).arguments
        let settings = try #require(try JSONSerialization.jsonObject(with: Data(arguments[1].utf8)) as? [String: Any])
        let permissions = try #require(settings["permissions"] as? [String: Any])
        let allow = try #require(permissions["allow"] as? [String]), ask = try #require(permissions["ask"] as? [String])
        #expect(allow.contains("Bash(acli jira:*)") && allow.contains("Bash(todd plugin run sample:*)") && !allow.contains("Bash(todd:*)"))
        #expect(ask.contains("Bash(todd plugin run other:*)") && !ask.contains("Bash(todd plugin run:*)"))
        #expect((permissions["deny"] as? [String])?.contains("Edit") == true && permissions["defaultMode"] as? String == "default")
        #expect(arguments.last?.contains("調べて") == true && arguments.last?.contains("acli jira") == true)
        let codex = try chats.startPluginChat(id, plugin: plugin.id, request: "調べて", agent: .codex)
        let options = AgentCommand(codex, cli: "todd", paths: paths, plugin: plugin).arguments
        #expect(options.contains("approvals_reviewer=\"user\"") && options.contains("on-request"))
    }

    @Test func creationFromTimelineNotifiesTheLink() throws {
        try plugin("events: [created]")
        let timeline = try TimelineStore(paths: paths)
        try timeline.save(FetchResult(items: [
            FetchedItem(externalId: "1", occurredAt: Date(), title: "課題", summary: nil, author: nil, url: "https://example.com/APP-1"),
        ], cursor: nil, hasMore: false), "source")
        _ = try timeline.addTask(from: try #require(try timeline.entries().first), to: tasks)
        try host.deliverEvents()
        #expect(requests().contains(#""links":[{"title":"課題","url":"https://example.com/APP-1"}]"#))
    }
}
