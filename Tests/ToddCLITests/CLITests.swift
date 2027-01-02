import Foundation
import Testing

/// ビルドした `todd` を、独立した保存先で実行する。
struct CommandLineTool: ~Copyable {
    struct Result {
        let status: Int32
        let output: String
        let error: String

        func json() throws -> Any { try JSONSerialization.jsonObject(with: Data(output.utf8)) }
        func object() throws -> [String: Any] { try #require(try json() as? [String: Any]) }
        func array() throws -> [[String: Any]] { try #require(try json() as? [[String: Any]]) }
    }

    let root = URL.temporaryDirectory.appending(path: "todd-cli-\(UUID().uuidString)", directoryHint: .isDirectory)

    deinit { try? FileManager.default.removeItem(at: root) }

    func run(_ arguments: String..., input: String = "", tab: String? = nil) throws -> Result {
        try run(arguments, input: input, tab: tab)
    }

    /// アプリの代わりに、タブの記録を作る。
    func addTab(_ id: String, _ kind: String, agent: String = "codex", task: String? = nil, repository: String? = nil, stage: String? = nil, plugin: String? = nil) throws {
        _ = try run("chat", "list")
        let sqlite = Process()
        sqlite.executableURL = URL(filePath: "/usr/bin/sqlite3")
        sqlite.arguments = [root.appending(path: "local/state.sqlite").path,
            "INSERT INTO chat_tabs (id, kind, agent, folder, task, repository, stage, plugin) VALUES ('\(id)', '\(kind)', '\(agent)', '\(root.appending(path: "data").standardizedFileURL.path)', \(task.map { "'\($0)'" } ?? "NULL"), \(repository.map { "'\($0)'" } ?? "NULL"), \(stage.map { "'\($0)'" } ?? "NULL"), \(plugin.map { "'\($0)'" } ?? "NULL"));"]
        try sqlite.run()
        sqlite.waitUntilExit()
        try #require(sqlite.terminationStatus == 0)
    }

    func run(_ arguments: [String], input: String = "", tab: String? = nil) throws -> Result {
        // オーナーのリポジトリに触れない `ghq` を置く。
        let ghq = root.appending(path: "bin/ghq"), source = root.appending(path: "src").path
        if !FileManager.default.fileExists(atPath: ghq.path) {
            try FileManager.default.createDirectory(at: ghq.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\nif [ \"$1\" = root ]; then echo '\(source)'; else find '\(source)' -maxdepth 4 -name .git 2>/dev/null | sed 's,/.git$,,'; fi\n"
                .write(to: ghq, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ghq.path)
        }
        let process = Process()
        process.executableURL = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "todd")
        process.arguments = arguments
        process.environment = [
            "TODD_DATA_DIR": root.appending(path: "data").path, "TODD_LOCAL_DIR": root.appending(path: "local").path,
            "PATH": "\(root.path)/bin:/usr/bin:/bin", "HOME": root.path,
        ]
        process.environment?["TODD_TAB_ID"] = tab
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        (process.standardInput, process.standardOutput, process.standardError) = (stdin, stdout, stderr)
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        let error = try stderr.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return Result(
            status: process.terminationStatus,
            output: String(decoding: output, as: UTF8.self), error: String(decoding: error, as: UTF8.self)
        )
    }

    private final class Marker {}
}

@Suite struct CLITests {
    @Test func pluginChatsRunTheirPluginOnTheirTask() throws {
        let todd = CommandLineTool()
        func add(_ title: String) throws -> String { try #require(try todd.run("task", "add", "--title", title, "--json").object()["id"] as? String) }
        let id = try add("対象"), other = try add("別")
        for plugin in ["sample", "another"] {
            let folder = todd.root.appending(path: "local-plugins/\(plugin)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "id: \(plugin)\nname: \(plugin)\nversion: 1.0.0\nprotocolVersion: 1\nicon: ticket\nexecutable: ./run\nfetch: false\nactions: [{id: ask, label: 聞く, target: task}]\n"
                .write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
            try "#!/bin/sh\ncat >/dev/null; echo '{\"prompt\":\"調べて\"}'\n".write(to: folder.appending(path: "run"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: "run").path)
        }
        try "plugins:\n- {id: sample, enabled: true}\n- {id: another, enabled: true}\n"
            .write(to: todd.root.appending(path: "data/config.yaml"), atomically: true, encoding: .utf8)
        try todd.addTab("chat", "plugin", task: id, plugin: "sample")
        let result = try todd.run("plugin", "run", "sample", "ask", "--task", id, tab: "chat")
        // CLIからはチャットを始めず、依頼文を見せる。
        #expect(result.status == 0 && result.output.contains("チャットは始めていません") && result.output.contains("調べて"))
        #expect(try todd.run("plugin", "run", "another", "ask", "--task", id, tab: "chat").status != 0)
        #expect(try todd.run("plugin", "run", "sample", "ask", "--task", other, tab: "chat").status != 0)
        #expect(try todd.run("task", "section", other, "Status", "--body-file", "-", input: "x", tab: "chat").status != 0)
        #expect(try todd.run("task", "section", id, "Status", "--body-file", "-", input: "x", tab: "chat").status == 0)
        #expect(try todd.run("task", "done", id, tab: "chat").status != 0)
        #expect(try todd.run("plugin", "run", "sample", "--completion", "--task", id, tab: "chat").error.contains("--task を指定したボタンだけ"))
        #expect(try todd.run("plugin", "run", "sample", "ask", tab: "chat").error.contains("--task を指定したボタンだけ"))
    }

    @Test func taskTimeline() throws {
        let todd = CommandLineTool()
        let source = try #require(try todd.run("task", "add", "--title", "調査", "--json").object()["id"] as? String)
        let items = try todd.run("timeline", "list", "--plugin", "todd", "--json").array()
        #expect(items.count == 1)
        let event = try #require(items.first?["id"] as? String)
        let draft = try #require(try todd.run("timeline", "task", event, "--json").object()["id"] as? String)
        let body = try todd.run("task", "show", draft, "--json").object()["body"] as? String
        #expect(body?.contains("- [[\(source)|調査]]") == true)
        #expect(try todd.run("config", "set", "showToddEvents", "false").status == 0)
        #expect(try todd.run("config", "get", "showToddEvents", "--json").object()["showToddEvents"] as? String == "false")
        #expect(try todd.run("timeline", "list", "--json").array().isEmpty)
        #expect(try todd.run("config", "set", "showToddEvents", "true").status == 0)
        #expect(try todd.run("timeline", "list", "--json").array().count == 2)
    }

    @Test func dailyWorkflow() throws {
        let todd = CommandLineTool()
        let added = try todd.run("task", "add", "--title", "UIを実装する", "--group", "today", "--type", "coding", "--json")
        #expect(added.status == 0)
        let id = try #require(try added.object()["id"] as? String)
        #expect(try added.object()["group"] as? String == "today")

        #expect(try todd.run("task", "section", String(id.suffix(8)), "Status", "--body-file", "-", input: "着手した\n").status == 0)
        #expect(try todd.run("select", id).status == 0)
        let current = try todd.run("current", "--json").object()
        #expect((current["body"] as? String)?.contains("## Status\n着手した\n") == true)

        #expect(try todd.run("task", "wait", "current", "ai").status == 0)
        #expect(try todd.run("task", "list", "--waiting", "ai", "--json").array().count == 1)
        #expect(try todd.run("task", "list", "--waiting", "owner", "--json").array().isEmpty)

        let child = try #require(try todd.run("task", "add", "--title", "子", "--parent", "current", "--json").object()["id"] as? String)
        let refused = try todd.run("task", "done", id, "--json")
        #expect(refused.status == 4)
        #expect(refused.output.isEmpty)
        let failure = try #require(try JSONSerialization.jsonObject(with: Data(refused.error.utf8)) as? [String: [String: String]])
        #expect(failure["error"]?["code"] == "confirmationRequired")

        #expect(try todd.run("task", "done", id, "--with-subtasks").status == 0)
        #expect(try todd.run("task", "list", "--json").array().isEmpty)
        #expect(try todd.run("task", "list", "--group", "done", "--json").array().compactMap { $0["id"] as? String } == [id, child])
    }

    @Test func chatsCanOnlyPassTextThroughStandardInput() throws {
        let todd = CommandLineTool()
        let file = todd.root.appending(path: "secret")
        try FileManager.default.createDirectory(at: todd.root, withIntermediateDirectories: true)
        let body = "## Context\n秘密\n## Goal\n## Links\n## Status\n## Next Action\n## Logs\n"
        try body.write(to: file, atomically: true, encoding: .utf8)
        try todd.addTab("resident", "resident")
        #expect(try todd.run("task", "add", "--title", "a", "--body-file", file.path).status == 0)
        #expect(try todd.run("task", "add", "--title", "b", "--body-file", file.path, tab: "resident").status != 0)
        #expect(try todd.run("task", "add", "--title", "c", "--body-file", "-", input: body, tab: "resident").status == 0)
        #expect(try todd.run("config", "set", "dataRoot", todd.root.path, tab: "resident").status != 0)
    }

    /// Claude Codeでは、ツールの許可でオーナーが確認する。確認を挟めないCodexと、端末のない実行は断る。
    @Test func pluginsAreEnabledOnlyWithTheOwnersConfirmation() throws {
        let todd = CommandLineTool()
        let folder = todd.root.appending(path: "local-plugins/sample")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
            {id: sample, name: 見本, version: 0.1.0, protocolVersion: 1, icon: star, executable: ./run,
             settings: [{key: query, label: 条件, type: string, default: a}]}
            """.write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        #expect(FileManager.default.createFile(atPath: folder.appending(path: "run").path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        for id in ["other", "hc"] {
            let terminal = todd.root.appending(path: "local-plugins/\(id)")
            try FileManager.default.copyItem(at: folder, to: terminal)
            try "id: \(id)\nname: x\nversion: '1'\nprotocolVersion: 1\nkind: terminal\nicon: x\nexecutable: ./run\n"
                .write(to: terminal.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        }
        func plugin(_ id: String) throws -> [String: Any] {
            try #require(try todd.run("plugin", "list", "--json").array().first { $0["id"] as? String == id })
        }
        try todd.addTab("codex", "resident")
        try todd.addTab("claude", "manual", agent: "claude")
        try todd.addTab("draft", "draft", agent: "claude")
        for tab in ["codex", "draft", "closed", nil] {
            #expect(try todd.run("plugin", "enable", "sample", input: "y\n", tab: tab).status != 0)
            #expect(try todd.run("plugin", "use", "other", input: "y\n", tab: tab).status != 0)
        }
        #expect(try plugin("sample")["enabled"] as? Bool == false && plugin("other")["enabled"] as? Bool == false)

        #expect(try todd.run("plugin", "enable", "other", tab: "claude").status != 0)
        #expect(try todd.run("plugin", "enable", "sample", tab: "claude").status == 0)
        #expect(try todd.run("plugin", "set", "sample", "query", "c", tab: "claude").status == 0)
        #expect(try plugin("sample")["enabled"] as? Bool == true && (plugin("sample")["settings"] as? [String: String]) == ["query": "c"])
        #expect(try todd.run("plugin", "set", "sample", "query", String(repeating: "x", count: 501)).status == 2)
        #expect(try todd.run("plugin", "disable", "sample").status == 0)
        #expect(try plugin("sample")["enabled"] as? Bool == false)

        // 使用中のツールは、TODDが切り替えるまで変わらない。
        let settings = todd.root.appending(path: "local-settings")
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        try #"{"choice":{"plugin":"hc","settings":{}}}"#.write(to: settings.appending(path: "terminal-in-use.json"), atomically: true, encoding: .utf8)
        #expect(try todd.run("plugin", "use", "sample", tab: "claude").status != 0)
        #expect(try todd.run("plugin", "use", "other", tab: "claude").status == 0)
        #expect(try plugin("hc")["enabled"] as? Bool == true && plugin("other")["isSwitchPending"] as? Bool == true)
        #expect(try todd.run("plugin", "use", "hc", tab: "claude").status == 0)
        #expect(try plugin("other")["isSwitchPending"] as? Bool == false)
    }

    private static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// 置いたプラグインのフォルダを返す。
    private func addPlugin(_ name: String, _ script: String, manifest: String = "", in todd: borrowing CommandLineTool) throws -> String {
        let folder = todd.root.appending(path: "source/\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "id: sample-\(name)\nname: 見本\nversion: 0.1.0\nprotocolVersion: 1\nicon: star\nexecutable: ./run\n\(manifest)"
            .write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        #expect(FileManager.default.createFile(atPath: folder.appending(path: "run").path, contents: Data("#!/bin/sh\n\(script)".utf8), attributes: [.posixPermissions: 0o755]))
        return folder.path
    }

    /// 見本と、文書に載せた見本が、同じ内容で動く。
    @Test func checksTheExamplePlugin() throws {
        let todd = CommandLineTool(), folder = Self.repository.appending(path: "examples/plugins/disk-space")
        let result = try todd.run("plugin", "check", folder.path, "--json")
        let check = try #require(try result.array().first)
        #expect(result.status == 0 && check["id"] as? String == "disk-space" && check["items"] as? Int == 1)
        #expect((check["warnings"] as? [String])?.isEmpty == true)
        #expect(try todd.run("plugin", "check", folder.deletingLastPathComponent().path).status == 0)

        let guide = try String(contentsOf: Self.repository.appending(path: "docs/plugin-guide.md"), encoding: .utf8)
        for file in ["plugin.yaml", "run"] {
            #expect(guide.contains(try String(contentsOf: folder.appending(path: file), encoding: .utf8)), "\(file) が文書の見本と違います")
        }
    }

    @Test func checksPluginsWithoutSavingAnything() throws {
        let todd = CommandLineTool(), now = Date().formatted(.iso8601)
        func error(_ name: String) throws -> String? {
            let result = try todd.run("plugin", "check", todd.root.appending(path: "source/\(name)").path, "--json")
            #expect(result.status == 1)
            return try result.array().first?["error"] as? String
        }
        let good = try addPlugin("good", """
            cat > request.json
            echo '{"items":[{"externalId":"1","occurredAt":"\(now)","title":"件名","url":"ftp://example.com"},{"externalId":"2","occurredAt":"2000-01-01T00:00:00Z","title":"古い"}],"cursor":1}'
            """, manifest: "settings: [{key: query, label: 条件, type: string, default: a}]", in: todd)
        let check = try #require(try todd.run("plugin", "check", good, "--json").array().first)
        #expect(check["items"] as? Int == 2 && (check["samples"] as? [[String: Any]])?.count == 1)
        #expect((check["warnings"] as? [String])?.count == 2)
        let request = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(filePath: good).appending(path: "request.json"))) as? [String: Any]
        #expect(request?["settings"] as? [String: String] == ["query": "a"] && request?["cursor"] is NSNull)

        _ = try addPlugin("terminal", #"grep -q '"method":"list"' && echo '{"terminals":[]}'"#, manifest: "kind: terminal", in: todd)
        #expect(try todd.run("plugin", "check", todd.root.appending(path: "source/terminal").path).status == 0)

        _ = try addPlugin("json", "echo '{'", in: todd)
        #expect(try error("json")?.contains("応答を読み取れません") == true)
        _ = try addPlugin("exit", "echo 未認証です >&2; exit 3", in: todd)
        #expect(try error("exit") == "未認証です")
        _ = try addPlugin("missing", "", manifest: "requires: [no-such-command]\nsetup: 導入してください", in: todd)
        #expect(try error("missing")?.contains("導入してください") == true)
        _ = try addPlugin("manifest", "", manifest: "protocolVersion: [", in: todd)
        #expect(try error("manifest")?.contains("plugin.yaml") == true)
        _ = try addPlugin("bundled", "", in: todd)
        try "id: gmail\nname: x\nversion: '1'\nprotocolVersion: 1\nicon: x\nexecutable: ./run\n"
            .write(to: todd.root.appending(path: "source/bundled/plugin.yaml"), atomically: true, encoding: .utf8)
        #expect(try error("bundled")?.contains("同梱") == true)

        // 並べたフォルダでは、1つに問題があっても残りを確かめる。plugin.yamlのないフォルダは数えない。
        try FileManager.default.createDirectory(at: todd.root.appending(path: "source/docs"), withIntermediateDirectories: true)
        let all = try todd.run("plugin", "check", todd.root.appending(path: "source").path, "--json")
        #expect(try all.status == 1 && all.array().count == 7 && all.array().count { $0["error"] == nil } == 2)
        #expect(try todd.run("plugin", "check", todd.root.appending(path: "source/docs").path).status == 3)

        for folder in ["data", "local", "local-plugins", "local-settings"] {
            #expect(!FileManager.default.fileExists(atPath: todd.root.appending(path: folder).path))
        }
    }

    /// 任意のプログラムを動かすので、確認を挟めないチャットのCodexと、裏で進む作成のAIからは断る。
    @Test func limitsWhichAgentsCanCheckPlugins() throws {
        let todd = CommandLineTool()
        let folder = try addPlugin("good", "echo ran > ran; echo '{\"items\":[]}'", in: todd)
        let ran = URL(filePath: folder).appending(path: "ran").path
        try todd.addTab("codex", "resident")
        try todd.addTab("codex-grill", "grill", stage: "interviewing")
        try todd.addTab("draft", "draft", agent: "claude")
        for tab in ["codex", "codex-grill", "draft", "closed"] {
            #expect(try todd.run("plugin", "check", folder, tab: tab).status == 2)
        }
        #expect(!FileManager.default.fileExists(atPath: ran))
        try todd.addTab("claude", "manual", agent: "claude")
        try todd.addTab("claude-work", "work", agent: "claude")
        try todd.addTab("codex-work", "work")
        for tab in ["claude", "claude-work", "codex-work", nil] {
            #expect(try todd.run("plugin", "check", folder, tab: tab).status == 0)
        }
        // 読み取りに失敗していても空の応答は返せるので、0件は知らせる。
        #expect(try todd.run("plugin", "check", folder).output.contains("0件です"))
    }

    /// `enable` と同じく、オーナーが確かめられるときだけ取り込み、削除する。
    @Test func installsPluginsOnlyWithTheOwnersConfirmation() throws {
        let todd = CommandLineTool(), installed = todd.root.appending(path: "local-plugins/sample-good").path
        let folder = try addPlugin("good", "echo '{\"items\":[]}'", in: todd)
        _ = try addPlugin("broken", "", manifest: "protocolVersion: [", in: todd)
        try todd.addTab("codex", "resident")
        try todd.addTab("draft", "draft", agent: "claude")
        try todd.addTab("work", "work", agent: "claude")
        for tab in ["codex", "draft", "work", "closed", nil] {
            #expect(try todd.run("plugin", "install", folder, input: "y\n", tab: tab).status == 2)
        }
        #expect(!FileManager.default.fileExists(atPath: installed))

        try todd.addTab("claude", "manual", agent: "claude")
        let result = try todd.run("plugin", "install", todd.root.appending(path: "source").path, "--json", tab: "claude")
        #expect(result.status == 0 && result.error.contains("取り込めません"))
        #expect(try result.array().map { $0["id"] as? String } == ["sample-good"] && result.array().first?["enabled"] as? Bool == false)
        #expect(try todd.run("plugin", "install", todd.root.appending(path: "source/broken").path, tab: "claude").status == 1)

        for tab in ["codex", "work", nil] { #expect(try todd.run("plugin", "remove", "sample-good", input: "y\n", tab: tab).status == 2) }
        #expect(FileManager.default.fileExists(atPath: installed))
        #expect(try todd.run("plugin", "remove", "sample-good", tab: "claude").status == 0)
        #expect(!FileManager.default.fileExists(atPath: installed))
        #expect(try todd.run("plugin", "remove", "sample-good", tab: "claude").status == 3)
    }

    /// 許可の設定がないCodexでも、裏で進むタブからは、対象のタスクに書くことしかできない。
    @Test func backgroundTabsCanOnlyWriteTheirTask() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        let other = try #require(try todd.run("task", "add", "--title", "b", "--json").object()["id"] as? String)
        try todd.addTab("draft", "draft", task: id)
        try todd.addTab("work", "work", task: id)
        try todd.addTab("resident", "resident")
        for tab in ["draft", "work"] {
            #expect(try todd.run("task", "section", id, "Status", "--body-file", "-", input: "b", tab: tab).status == 0)
            #expect(try todd.run("task", "section", other, "Status", "--body-file", "-", input: "b", tab: tab).status == 2)
            #expect(try todd.run("task", "--help", tab: tab).status == 0)
            for command in [["task", "done", id], ["task", "delete", id], ["task", "purge", "--all"], ["task", "add", "--title", "x"], ["workspace", "start", id]] {
                #expect(try todd.run(command, tab: tab).status == 2)
            }
        }
        #expect(try todd.run("task", "edit", id, "--title", "c", tab: "draft").status == 0)
        #expect(try todd.run("task", "edit", id, "--title", "c", tab: "work").status == 2)
        #expect(try todd.run("task", "edit", id, "--body-file", "-", input: "全部", tab: "draft").status == 2)
        // 場所を特定するAIは、読み取りと、対象のタスクへの登録だけができる。Grillが始まれば、本文も書ける。
        try todd.addTab("locating", "grill", task: id, stage: "locating")
        try todd.addTab("grill", "grill", task: id, stage: "interviewing")
        let another = try #require(try todd.run("task", "add", "--title", "other", "--json").object()["id"] as? String)
        try FileManager.default.createDirectory(at: todd.root.appending(path: "src/example.com/me/located/.git"), withIntermediateDirectories: true)
        let locate = ["--repository", "example.com/me/located"]
        #expect(try todd.run(["workspace", "set", id] + locate, tab: "locating").status == 0)
        #expect(try todd.run(["workspace", "set", another] + locate, tab: "locating").status == 2)
        #expect(try todd.run("workspace", "unset", id, "--repository", "located", tab: "locating").status == 2)
        #expect(try todd.run("task", "section", id, "Status", "--body-file", "-", input: "b", tab: "locating").status == 2)
        #expect(try todd.run("task", "section", id, "Status", "--body-file", "-", input: "b", tab: "grill").status == 0)
        #expect(try todd.run("workspace", "unset", id, "--repository", "located", tab: "grill").status == 0)
        #expect(try todd.run("grill", "finish", id, tab: "locating").status == 0)
        // 記録のないタブには、狭い方の制限をかける。
        #expect(try todd.run("task", "section", id, "Status", "--body-file", "-", input: "b", tab: "unknown").status == 2)
        #expect(try todd.run("task", "done", id, tab: "resident").status == 0)
    }

    /// 成果物の登録と宣言はAIが行い、確認と完了の画面はオーナーだけが使う。
    @Test func agentsDeclareAndOwnersConfirm() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        let other = try #require(try todd.run("task", "add", "--title", "b", "--json").object()["id"] as? String)
        try todd.addTab("work", "work", task: id, repository: "example.com/me/app")
        try todd.addTab("resident", "resident")
        try todd.addTab("draft", "draft", task: id)
        func add(_ task: String, tab: String) throws -> Int32 {
            try todd.run("task", "output", "add", task, "--url", "https://example.com/doc", "--title", "文書", tab: tab).status
        }
        #expect(try add(id, tab: "work") == 0 && add(other, tab: "work") == 2 && add(id, tab: "draft") == 2)
        #expect(try todd.run("task", "output", "remove", id, "--url", "https://example.com/doc", tab: "work").status == 2)
        for tab in ["work", "resident"] {
            #expect(try todd.run("task", "output", "confirm", id, "--url", "https://example.com/doc", tab: tab).status == 2)
            #expect(try todd.run("completion", "open", id, tab: tab).status == 2)
        }
        #expect(try todd.run("workspace", "finish", id).status != 0 && todd.run("workspace", "finish", other, tab: "work").status == 2)
        func show() throws -> [String: Any] { try todd.run("completion", "show", id, "--json").object() }
        #expect(try show()["isCandidate"] as? Bool == false)
        #expect(try todd.run("workspace", "finish", id, tab: "work").status == 0)
        #expect(try todd.run("task", "output", "confirm", id, "--url", "https://example.com/doc").status == 0)
        #expect(try todd.run("task", "github", "add", id, "--url", "https://github.com/me/app/pull/1").status == 0)
        let shown = try show(), output = try #require((shown["outputs"] as? [[String: Any]])?.first), pull = try #require((shown["pullRequests"] as? [[String: Any]])?.first)
        #expect(shown["title"] as? String == "a" && shown["isCandidate"] as? Bool == true)
        #expect(output["title"] as? String == "文書" && output["confirmed"] as? Bool == true && pull["state"] as? String == "unknown")
        // アプリが動いていなければ、開けないことを知らせる。
        #expect(try todd.run("completion", "open", id).status == 1)
        #expect(try todd.run("task", "done", id).status == 0)
    }

    /// Herdrのmodは、スペースのフォルダからタスクを調べる。
    @Test func locatesTasksOfFolders() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        // 以前の版と同じ場所のフォルダは、タスクに書かなくても作業場とみなす。
        let folder = todd.root.appending(path: "data/work/\(id)/sub").path, other = todd.root.appending(path: "other").path
        for path in [folder, other] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        for path in ["data/work/\(id)/.todd", "other/.todd"] {
            try #"{"task":"\#(id)"}"#.write(to: todd.root.appending(path: path), atomically: true, encoding: .utf8)
        }
        let found = try todd.run("workspace", "locate", "--json", "--", other, folder, "/none").array()
        #expect(found.count == 1 && found[0]["folder"] as? String == folder && found[0]["task"] as? String == id && found[0]["done"] as? Bool == false)
        // アプリが動いていなければ、選択も変えない。
        #expect(try todd.run("select", id, "--open").status == 1 && todd.run("current").status == 3)
    }

    @Test func bodiesMustHaveEveryHeadingInOrder() throws {
        let todd = CommandLineTool()
        func body(_ sections: [(String, String)]) -> String { sections.map { "## \($0.0)\n\($0.1)\n" }.joined(separator: "\n") + "\n---\n# Note\n" }
        let names = ["Context", "Goal", "Links", "Status", "Next Action", "Logs"], empty = names.map { ($0, "") }
        let added = try todd.run("task", "add", "--title", "a", "--body-file", "-", "--json", input: body(empty))
        let id = try #require(try added.object()["id"] as? String)
        #expect(added.error.isEmpty)

        var swapped = empty
        swapped.swapAt(1, 3)
        for (broken, reason) in [("背景だけ", "## Context、## Goal"), (body(empty.filter { $0.0 != "Status" }), "見出しがありません: ## Status"), (body(swapped), "順番が違います")] {
            for command in [["task", "add", "--title", "b"], ["task", "edit", id]] {
                let refused = try todd.run(command + ["--body-file", "-"], input: broken)
                #expect(refused.status == 2 && refused.error.contains(reason) && refused.error.contains("## Context\n## Goal\n## Links"))
            }
        }
        #expect(try todd.run("task", "list", "--json").array().count == 1)

        // 分量は知らせるだけで、書き込みは止めない。
        let long = body(empty.map { ($0.0, $0.0 == "Goal" ? "1\n2" : $0.0 == "Next Action" ? "1\n\n2\n3" : $0.0 == "Status" ? "1\n2\n3\n4" : "") })
        let edited = try todd.run("task", "edit", id, "--body-file", "-", "--json", input: long)
        #expect(edited.status == 0 && edited.error.contains("Goalが2行") && edited.error.contains("Statusが4行") && !edited.error.contains("Next Action"))
        #expect(try edited.object()["id"] as? String == id)
        #expect(try todd.run("task", "section", id, "Next Action", "--body-file", "-", input: "1\n2\n3").error.isEmpty)
        let appended = try todd.run("task", "section", id, "Next Action", "--append", "--body-file", "-", "--json", input: "4")
        #expect(try appended.object()["id"] as? String == id && appended.error.contains("Next Actionが4行"))
        #expect(try todd.run("task", "add", "--help").output.contains("## Next Action"))
    }

    @Test func instructionsIncludeTheOwnersOwn() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        let common = try todd.run("instructions")
        #expect(common.status == 0 && common.output.contains("## 本文の書き方") && !common.output.contains("# オーナーの指示"))
        let file = todd.root.appending(path: "data/instructions.md")
        try "敬体で書く\n".write(to: file, atomically: true, encoding: .utf8)
        let both = try todd.run("instructions").output
        #expect(both.hasPrefix(common.output.trimmingCharacters(in: .newlines)) && both.contains("# オーナーの指示") && both.hasSuffix("敬体で書く\n"))
        #expect(try todd.run("instructions", "--json").object()["owner"] as? String == "敬体で書く")
        try todd.addTab("work", "work", task: id)
        try todd.addTab("draft", "draft", task: id)
        for tab in ["work", "draft", "unknown"] { #expect(try todd.run("instructions", tab: tab).output == both) }
    }

    /// TODDの外で開いたAIは、閉じるタブがないので、終わったことだけを残す。
    @Test func finishesOutsideTabsOnlyWriteLogs() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        #expect(try todd.run("grill", "finish", id).status == 0)
        #expect(try todd.run("draft", "finish", id).status == 0)
        let body = try #require(try todd.run("task", "show", id, "--json").object()["body"] as? String)
        #expect(body.contains("| TODD | Grillを終えた |") && body.contains("| TODD | AIが内容を書いた |"))
        // タブの中では、対象を確かめる。
        try todd.addTab("grill", "grill", task: "other", stage: "interviewing")
        #expect(try todd.run("grill", "finish", id, tab: "grill").status == 2)
        #expect(try todd.run("draft", "finish", id, tab: "grill").status == 2)
    }

    @Test func purgesOnlyTrashedTasks() throws {
        let todd = CommandLineTool()
        func add(_ title: String) throws -> String { try #require(try todd.run("task", "add", "--title", title, "--json").object()["id"] as? String) }
        let first = try add("a"), second = try add("b"), third = try add("c")
        let refused = try todd.run("task", "purge", first)
        #expect(refused.status == 2 && refused.error.contains("ゴミ箱にないタスク"))
        #expect(try todd.run("task", "purge").status == 2)
        #expect(try todd.run("task", "purge", first, "--all").status == 2)
        for id in [first, second, third] { #expect(try todd.run("task", "delete", id).status == 0) }

        let purged = try todd.run("task", "purge", String(first.suffix(12)), "--json")
        #expect(purged.status == 0)
        #expect(try purged.object()["purged"] as? [String] == [first])
        #expect(try todd.run("task", "restore", first).status == 3)
        let all = try todd.run("task", "purge", "--all", "--json")
        #expect(all.status == 0)
        #expect(try all.object()["purged"] as? [String] == [second, third])
        #expect(try todd.run("task", "list", "--deleted", "--json").array().isEmpty)
        #expect(try todd.run("task", "show", first).status == 3)
    }

    @Test func grillReadsOnlyRepositoriesOfGhq() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        try todd.addTab("grill", "grill", task: id, stage: "interviewing")
        try todd.addTab("work", "work", task: id)
        try FileManager.default.createDirectory(at: todd.root.appending(path: "src/example.com/me/app/.git"), withIntermediateDirectories: true)
        let read = ["grill", "read", id, "--repository"]
        #expect(try todd.run(read + ["example.com/me/none"], tab: "grill").status != 0)
        for tab in ["work", "unknown"] { #expect(try todd.run(read + ["app"], tab: tab).status != 0) }
        // TODDの外では、場所を返すだけで、再開を求めない。
        let outside = try todd.run(read + ["app", "--json"]).array()
        #expect(outside.first?["restart"] as? Bool == false && (outside.first?["path"] as? String)?.hasSuffix("example.com/me/app") == true)
        #expect(try !todd.run(read + ["app"]).output.contains("再開"))
        let items = try todd.run(read + ["app", "--json"], tab: "grill").array()
        #expect(items.first?["repository"] as? String == "example.com/me/app")
        // このMacにあれば、取得せずに場所を返す。HTTPSとSSHでないURLは断る。
        let got = try todd.run("repository", "get", "https://example.com/me/app.git", "--json", tab: "grill").object()
        #expect((got["path"] as? String)?.hasSuffix("src/example.com/me/app") == true)
        for url in ["file:///tmp/app", "http://example.com/me/app", "--upload-pack=x"] {
            #expect(try todd.run(["repository", "get", "--", url], tab: "grill").status != 0)
        }
        #expect(try todd.run("repository", "get", "https://example.com/me/app", tab: "work").status != 0)
    }

    @Test func registeredHookIsSilentOutsideWorkspaces() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        let input = #"{"hook_event_name":"UserPromptSubmit","session_id":"s","cwd":"/"}"#
        for agent in ["claude", "codex"] {
            let result = try todd.run("hook", "--agent", agent, input: input)
            #expect(result.status == 0 && result.output.isEmpty && result.error.isEmpty)
        }
        // 読めない入力でも、AIの作業は止めない。
        #expect(try todd.run("hook", "--agent", "claude", input: "{").status == 0)
        try todd.addTab("work", "work", task: id)
        #expect(try todd.run("hook", "--agent", "codex", input: input, tab: "work").output.isEmpty)
        #expect(try todd.run("task", "log", id, "--body-file", "-", input: "書いた", tab: "work").error.isEmpty)
    }

    @Test func recordsWorkspaces() throws {
        let todd = CommandLineTool()
        try FileManager.default.createDirectory(at: todd.root.appending(path: "src/example.com/me/app/.git"), withIntermediateDirectories: true)
        let id = try #require(try todd.run("task", "add", "--title", "a", "--repository", "app", "--json").object()["id"] as? String)
        let other = try #require(try todd.run("task", "add", "--title", "b", "--json").object()["id"] as? String)
        let web = "example.com/me/web"
        try todd.addTab("draft", "draft", task: id)
        func link(_ task: String, _ tab: String) throws -> Int32 {
            try todd.run("task", "link", task, "--url", "https://example.com/\(tab)", "--title", tab, tab: tab).status
        }
        #expect(try link(id, "draft") == 0 && link(other, "draft") == 2)
        #expect(try todd.run("repository", "list", "--json", tab: "draft").array().map { $0["repository"] as? String } == ["example.com/me/app"])
        #expect(try todd.run("workspace", "set", id, "--repository", web, "--branch", "login", tab: "draft").status == 0)
        #expect(try todd.run("workspace", "set", other, "--repository", web, tab: "draft").status == 2)
        #expect(try todd.run("workspace", "set", id, "--repository", "none").status == 3)
        #expect(try todd.run("repository", "refresh", tab: "draft").status == 2)
        let task = try #require(try todd.run("task", "show", id, "--json").object()["task"] as? [String: Any])
        #expect((task["workspaces"] as? [[String: String]]) == [["repository": "example.com/me/app"], ["repository": web, "branch": "login"]])

        // リポジトリが複数あれば、作業のAIは、自分の行とログの追記しか書けない。
        try todd.addTab("work", "work", task: id, repository: web)
        func write(_ arguments: String...) throws -> Int32 {
            try todd.run(["task", "section", id] + arguments + ["--body-file", "-"], input: "x", tab: "work").status
        }
        func note(_ title: String, _ options: String...) throws -> Int32 {
            try todd.run(["task", "note", "set", id, "--title", title, "--body-file", "-"] + options, input: "x", tab: "work").status
        }
        #expect(try write("Status", "--repository", web) == 0 && note("Plan: web") == 0)
        #expect(try note("Plan") == 2 && note("Plan: app") == 2 && note("Note", "--owner") == 2)
        #expect(try todd.run("task", "log", id, "--body-file", "-", input: "設計を終えた\n", tab: "work").status == 0)
        #expect(try todd.run("task", "log", id, "--body-file", "-", input: "頼まれた").status == 0)
        func github(_ action: String, _ task: String) throws -> Int32 {
            try todd.run("task", "github", action, task, "--url", "https://github.com/o/r/pull/1", tab: "work").status
        }
        #expect(try github("add", id) == 0 && github("add", other) == 2 && github("remove", id) == 2)
        #expect(try link(id, "work") == 0 && link(other, "work") == 2 && link(id, "closed") == 2)
        let item = try todd.run("task", "show", id, "--json").object()["task"] as? [String: Any]
        #expect(item?["github"] as? [String] == ["https://github.com/o/r/pull/1"])
        #expect(try todd.run("task", "log", other, "--body-file", "-", input: "x", tab: "work").status == 2)
        let shown = try todd.run("task", "show", id, "--json").object()
        #expect((shown["notes"] as? [[String: Any]])?.map { $0["title"] as? String } == ["Note", "Plan: web"])
        #expect((shown["body"] as? String)?.contains("""
            ## Links
            - [draft](https://example.com/draft)
            - [PR r#1](https://github.com/o/r/pull/1)
            - [work](https://example.com/work)
            """) == true)
        // 場所と、担当のリポジトリの名前は、AIに書かせずに付ける。
        let body = try #require(shown["body"] as? String)
        #expect(body.contains(" | hc | web: 設計を終えた |") && body.contains(" | TODD | 頼まれた |"))
        #expect(try write("Status") == 2 && write("Logs") != 0 && write("Next Action") == 2 && write("Status", "--repository", "example.com/me/app") == 2)
        #expect(try todd.run("workspace", "unset", id, "--repository", "web").status == 0)
        #expect(try write("Next Action") == 0 && write("Logs") != 0 && note("Plan") == 0)
    }

    @Test func workspacesNeedTheApp() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        #expect(try todd.run("workspace", "start", id, "--no-repository").status == 1)
        #expect(try todd.run("workspace", "start", id, "--effort", "none").status == 2)
        // ultraはCodexだけが受け付ける。検証を通ると、アプリがないので止まる。
        #expect(try todd.run("workspace", "start", id, "--agent", "claude", "--effort", "ultra").status == 2)
        #expect(try todd.run("workspace", "start", id, "--agent", "codex", "--effort", "ultra", "--no-repository").status == 1)
        #expect(try todd.run("workspace", "clean", id).status == 3)
        #expect(try todd.run("workspace", "list", "--json").array().isEmpty)
    }

    @Test func attachesFiles() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        let files = ["a b.txt", "c.txt"].map { todd.root.appending(path: $0).path }
        for file in files { try "x".write(toFile: file, atomically: true, encoding: .utf8) }
        let before = try todd.run("task", "show", id, "--json").object()["body"] as? String
        let added = try todd.run(["task", "attach", String(id.suffix(8))] + files + ["--json"]).array()
        #expect(added.map { $0["link"] as? String } == ["[a b.txt](../attachments/\(id)/a%20b.txt)", "[c.txt](../attachments/\(id)/c.txt)"])
        #expect(FileManager.default.fileExists(atPath: try #require(added[0]["path"] as? String)))
        #expect(try todd.run("task", "show", id, "--json").object()["body"] as? String == before)
        #expect(try todd.run(["daily", "attach"] + files + ["--date", "2026-12-12"]).output
            == "[a b.txt](../attachments/2026-12-12/a%20b.txt)\n[c.txt](../attachments/2026-12-12/c.txt)\n")
        #expect(try todd.run("daily", "attach", files[0]).status == 0)
        #expect(try todd.run("task", "attach", id).status == 2)
        #expect(try todd.run("task", "attach", id, todd.root.path).status == 2)
        #expect(try todd.run("task", "attach", id, "/none").status == 3)
        // AIには、手元のファイルを、AIが読める場所へ写させない。
        for tab in ["resident", "manual", "grill", "draft", "work"] {
            try todd.addTab(tab, tab, task: id)
            #expect(try todd.run("task", "attach", id, files[0], tab: tab).status == 2)
            #expect(try todd.run("daily", "attach", files[0], "--date", "2026-01-01", tab: tab).status == 2)
        }
        #expect(!FileManager.default.fileExists(atPath: todd.root.appending(path: "data/attachments/2026-01-01").path))
    }

    @Test func exitCodes() throws {
        let todd = CommandLineTool()
        #expect(try todd.run("--help").status == 0)
        #expect(try todd.run("task", "unknown").status == 2)
        #expect(try todd.run("task", "add").status == 2)
        #expect(try todd.run("task", "add", "--title", " ").status == 2)
        #expect(try todd.run("task", "show", "abcdef").status == 3)
        #expect(try todd.run("current").status == 3)
        #expect(try todd.run("task", "add", "--title", "x", "--group", "なし").status == 3)
        #expect(try todd.run("daily", "show", "2026-02-30").status == 2)
        #expect(try todd.run("doctor").status == 0)
    }

    @Test func groupsTypesAndConfiguration() throws {
        let todd = CommandLineTool()
        #expect(try todd.run("group", "add", "今週").status == 0)
        #expect(try todd.run("task", "add", "--title", "x", "--group", "今週", "--json").object()["groupName"] as? String == "今週")
        #expect(try todd.run("type", "add", "writing", "--name", "執筆", "--icon", "pencil").status == 0)
        #expect(try todd.run("type", "list", "--json").array().count == 7)
        #expect(try todd.run("config", "set", "dayStartHour", "6").status == 0)
        #expect(try todd.run("config", "get", "dayStartHour", "--json").object()["dayStartHour"] as? String == "6")
        #expect(try todd.run("config", "set", "theme", "sepia").status == 0)
        #expect(try todd.run("config", "get", "theme", "--json").object()["theme"] as? String == "sepia")
        #expect(try todd.run("config", "set", "theme", "missing").status != 0)
        let mocha = "#1E1E2E,#F8F8FA,#CBA6F7,#1E1E2E,#11111B,#CDD6F4,#CBA6F7,#EBA0AC,#1E1E2E,#CDD6F4"
        #expect(try todd.run("config", "set", "colors", mocha).status == 0)
        #expect(try todd.run("config", "get", "theme", "--json").object()["theme"] as? String == "custom")
        #expect(try todd.run("config", "set", "colors", "#1E1E2E").status != 0)
        let replicas = try todd.run("sync", "--json").array()
        #expect(replicas.count == 1 && replicas.first?["isThisMac"] as? Bool == true)
        #expect(try todd.run("task", "add", "--title", "y", "--type", "unknown").error.contains("警告"))
    }
}

/// 見本のプラグインで、すべての拡張点をCLIから通す。
@Suite struct PluginExtensionCLITests {
    private func install(_ todd: borrowing CommandLineTool) throws {
        let sample = URL(filePath: #filePath).appending(path: "../../../examples/plugins/sample-tracker").standardized
        let plugins = todd.root.appending(path: "local-plugins", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sample, to: plugins.appending(path: "sample-tracker"))
        try FileManager.default.createDirectory(at: todd.root.appending(path: "data"), withIntermediateDirectories: true)
        try "plugins:\n- id: sample-tracker\n  enabled: true\n".write(to: todd.root.appending(path: "data/config.yaml"), atomically: true, encoding: .utf8)
    }

    @Test func sampleCoversEveryExtension() throws {
        let todd = CommandLineTool()
        try install(todd)
        let check = try todd.run("plugin", "check", todd.root.appending(path: "local-plugins/sample-tracker").path)
        #expect(check.status == 0 && check.output.contains("問題なし"), "\(check.output)\(check.error)")
        let id = try #require(try todd.run("task", "add", "--title", "確認", "--json").object()["id"] as? String)
        #expect(try todd.run("plugin", "run", "sample-tracker", "create", "--task", id, "--choices").output.contains("APP"))
        #expect(try todd.run("plugin", "run", "sample-tracker", "create", "--task", id, "--input", "project=OPS").status == 0)
        #expect(try todd.run("plugin", "run", "sample-tracker", "publish", "--task", id).status == 0)
        #expect(try todd.run("plugin", "run", "sample-tracker", "summarize", "--date", "2027-01-01").output.contains("2027-01-01"))
        #expect(try todd.run("plugin", "run", "sample-tracker", "open", "--task", id).output.hasPrefix("https://example.com/tracker/"))
        #expect(try todd.run("plugin", "run", "sample-tracker", "ask", "--task", id).status != 0)
        #expect(try todd.run("plugin", "run", "sample-tracker", "ask", "--task", id, "--input", "question=a\nb").output.contains("a\nb"))
        #expect(try todd.run("plugin", "view", id).output.contains("状態: open"))
        #expect(try todd.run("plugin", "run", "sample-tracker", "--completion", "--task", id).status == 0)
        #expect(try todd.run("task", "done", id).status == 0)
        let path = try #require((try todd.run("task", "show", id, "--json").object()["task"] as? [String: Any])?["path"] as? String)
        // 通知は、裏で起動した別のプロセスが行う。
        var text = ""
        for _ in 0..<100 where !text.contains("通知を受け取った: done") {
            Thread.sleep(forTimeInterval: 0.1)
            text = try String(contentsOfFile: path, encoding: .utf8)
        }
        #expect(text.contains("status: closed") && text.contains("通知を受け取った: done"), "\(text)")
    }

    @Test func onlyTrustedAICanRunPlugins() throws {
        let todd = CommandLineTool()
        try install(todd)
        try todd.addTab("codex", "resident")
        try todd.addTab("draft", "draft", agent: "claude")
        try todd.addTab("claude", "resident", agent: "claude")
        for tab in ["codex", "draft"] {
            #expect(try todd.run(["plugin", "run", "sample-tracker", "summarize"], tab: tab).status != 0)
        }
        #expect(try todd.run(["plugin", "run", "sample-tracker", "summarize"], tab: "claude").status == 0)
    }
}
