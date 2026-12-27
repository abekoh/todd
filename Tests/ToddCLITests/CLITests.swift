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

    func run(_ arguments: [String], input: String = "", tab: String? = nil) throws -> Result {
        let process = Process()
        process.executableURL = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "todd")
        process.arguments = arguments
        process.environment = [
            "TODD_DATA_DIR": root.appending(path: "data").path, "TODD_LOCAL_DIR": root.appending(path: "local").path,
            "PATH": "/usr/bin:/bin", "HOME": root.path,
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
    @Test func dailyWorkflow() throws {
        let todd = CommandLineTool()
        let added = try todd.run("task", "add", "--title", "UIを実装する", "--group", "today", "--type", "coding", "--json")
        #expect(added.status == 0)
        let id = try #require(try added.object()["id"] as? String)
        #expect(try added.object()["group"] as? String == "today")

        #expect(try todd.run("task", "section", String(id.suffix(8)), "状況", "--body-file", "-", input: "着手した\n").status == 0)
        #expect(try todd.run("select", id).status == 0)
        let current = try todd.run("current", "--json").object()
        #expect((current["body"] as? String)?.contains("## 状況\n着手した\n") == true)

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
        try "秘密".write(to: file, atomically: true, encoding: .utf8)
        #expect(try todd.run("task", "add", "--title", "a", "--body-file", file.path).status == 0)
        #expect(try todd.run("task", "add", "--title", "b", "--body-file", file.path, tab: "x").status != 0)
        #expect(try todd.run("task", "add", "--title", "c", "--body-file", "-", input: "本文", tab: "x").status == 0)
        #expect(try todd.run("config", "set", "dataRoot", todd.root.path, tab: "x").status != 0)
    }

    @Test func chatsCannotApprovePlugins() throws {
        let todd = CommandLineTool()
        let folder = todd.root.appending(path: "local-plugins/sample"), settings = todd.root.appending(path: "local-settings")
        for url in [folder, settings] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try """
            {id: sample, name: 見本, version: 0.1.0, protocolVersion: 1, icon: star, executable: ./run,
             settings: [{key: query, label: 条件, type: string, default: a}, {key: other, label: 別, type: string, default: b}]}
            """.write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        #expect(FileManager.default.createFile(atPath: folder.appending(path: "run").path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        func sample() throws -> [String: Any] {
            try #require(try todd.run("plugin", "list", "--json").array().first { $0["id"] as? String == "sample" })
        }
        #expect(try todd.run("plugin", "enable", "sample", input: "y\n", tab: "x").status != 0)
        #expect(try todd.run("plugin", "enable", "sample", input: "y\n").status != 0)
        #expect(try sample()["enabled"] as? Bool == false)

        // オーナーが有効にしたことにする。
        try #"{"sample":{}}"#.write(to: settings.appending(path: "plugins.json"), atomically: true, encoding: .utf8)
        #expect(try todd.run("plugin", "set", "sample", "query", "c").status == 0)
        #expect(try sample()["enabled"] as? Bool == true)
        #expect(try todd.run("plugin", "set", "sample", "query", String(repeating: "x", count: 501)).status == 2)
        #expect(try todd.run("plugin", "set", "sample", "query", "d", tab: "x").status == 0)
        #expect(try sample()["enabled"] as? Bool == false && sample()["needsApproval"] as? Bool == true)
        // 確認を待っている間は、オーナーが別の設定を変えても、AIの変更は承認されない。
        #expect(try todd.run("plugin", "set", "sample", "other", "e").status == 0)
        #expect(try sample()["needsApproval"] as? Bool == true)
    }

    /// 許可の設定がないCodexでも、裏で進む作成タブからは内容を書くことしかできない。
    @Test func draftTabsCanOnlyWriteTheTask() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        _ = try todd.run("chat", "list")
        let sqlite = Process()
        sqlite.executableURL = URL(filePath: "/usr/bin/sqlite3")
        sqlite.arguments = [todd.root.appending(path: "local/state.sqlite").path, """
            INSERT INTO chat_tabs (id, kind, agent, folder) VALUES ('d', 'draft', 'codex', ''), ('m', 'manual', 'codex', '');
            """]
        try sqlite.run()
        sqlite.waitUntilExit()
        #expect(sqlite.terminationStatus == 0)
        #expect(try todd.run("task", "section", id, "状況", "--body-file", "-", input: "b", tab: "d").status == 0)
        #expect(try todd.run("task", "--help", tab: "d").status == 0)
        for command in [["task", "done", id], ["task", "delete", id], ["task", "add", "--title", "x"], ["workspace", "start", id]] {
            #expect(try todd.run(command, tab: "d").status == 2)
        }
        #expect(try todd.run("task", "done", id, tab: "m").status == 0)
    }

    @Test func workspacesNeedAnApprovedRepository() throws {
        let todd = CommandLineTool()
        let id = try #require(try todd.run("task", "add", "--title", "a", "--json").object()["id"] as? String)
        #expect(try todd.run("workspace", "start", id).status == 4)
        let repository = todd.root.appending(path: "repo")
        try FileManager.default.createDirectory(at: repository.appending(path: ".git"), withIntermediateDirectories: true)
        #expect(try todd.run("workspace", "start", id, "--repository", repository.path, tab: "x").status == 4)
        #expect(try todd.run("task", "show", id, "--json").object()["repository"] == nil)
        #expect(try todd.run("workspace", "report", id, "状況", input: "x").status == 3)
        #expect(try todd.run("workspace", "list", "--json").array().isEmpty)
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
        #expect(try todd.run("task", "add", "--title", "y", "--type", "unknown").error.contains("警告"))
    }
}
