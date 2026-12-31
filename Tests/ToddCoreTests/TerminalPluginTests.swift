import Foundation
import Testing
@testable import HcPlugin
@testable import ToddCore

@Suite struct TerminalPluginTests {
    let root = URL.temporaryDirectory.appending(path: "todd-terminal-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let paths: ToddPaths
    let tasks: TaskStore
    var selection: TerminalSelection { TerminalSelection(tasks: tasks) }
    let environment = ["PATH": "/usr/bin:/bin"]

    init() throws {
        paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local"))
        tasks = try TaskStore(paths: paths)
    }

    private func choose(_ id: String?, _ settings: [String: String] = [:]) throws {
        try tasks.updateConfiguration {
            $0.terminal = id
            if let id { $0.plugins[id] = PluginConfiguration(settings: settings) }
        }
    }

    /// 受け取った要求を `request` に残し、決まった応答を返すプラグイン。
    private func add(_ id: String, _ manifest: String = "kind: terminal", response: String = #"{"terminals":[]}"#) throws -> Plugin {
        let folder = paths.plugins.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "id: \(id)\nname: \(id)\nversion: '1'\nprotocolVersion: 1\nicon: terminal\nexecutable: ./run\n\(manifest)\n"
            .write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        let run = folder.appending(path: "run")
        try "#!/bin/sh\ncat > request\necho '\(response)'\n".write(to: run, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path)
        return try Plugin(folder: folder)
    }

    private func request(_ id: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: paths.plugins.appending(path: "\(id)/request"))) as? [String: Any])
    }

    @Test func usesOnlyTheChosenPlugin() throws {
        // 同梱のものと同じ名前で追加されていても、選ぶまでは使わない。
        let hc = try add("hc"), other = try add("other", "kind: terminal\nsettings:\n  - {key: host, label: x, type: string, default: a}")
        #expect(throws: ToddError.self) { try selection.load(environment: environment) }
        try choose("hc")
        #expect(try selection.load(environment: environment).plugin == hc)
        try choose("other", ["host": "b"])
        let loaded = try selection.load(environment: environment)
        #expect(loaded.plugin == other && loaded.settings == ["host": .string("b")])
        // このMacになければ、代わりを使わない。
        try choose("missing")
        #expect(try #require(throws: ToddError.self) { try selection.load(environment: environment) }.message.contains("missing"))
    }

    /// 動いているAIは、起動したプラグインでしか止められない。
    @Test func keepsTheToolInUseUntilItIsSwitched() throws {
        let first = try add("first"), second = try add("second"), chats = try ChatStore(paths: paths)
        try choose("first")
        let runtime = ChatRuntime(tasks: tasks, chats: chats, cli: "todd", environment: environment)
        try runtime.begin()
        try choose("second")
        #expect(try selection.current().plugin == "first" && selection.configured().plugin == "second")
        #expect(try selection.load(environment: environment).plugin == first)
        try runtime.switchTerminal()
        #expect(try selection.load(environment: environment).plugin == second)
        #expect(try request("first")["method"] as? String == "list")
        // 別のものが使用中なら、古い方では起動しない。
        try selection.begin(selection.configured())
        #expect(throws: ToddError.self) { try runtime.begin() }
        // 記録は、AIが書き込める場所に置かない。
        let file = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
            .first { $0.lastPathComponent == "terminal-in-use.json" })
        #expect(!file.path.contains("/local/") && !file.path.contains("/data/"))
    }

    /// 状態を問い合わせている間に止めても、止める前の「作業中」を書き戻さない。
    @Test func haltingDuringARefreshLeavesNoWaitingState() async throws {
        let files = FileManager.default
        try tasks.prepare()
        let chats = try ChatStore(paths: paths), item = try tasks.add(title: "a"), tab = try chats.startWork(item.id, agent: .claude)
        _ = try add("slow")
        let folder = paths.plugins.appending(path: "slow")
        // 一覧を作ったあと、`release` が置かれるまで応答を遅らせる。
        try """
        #!/bin/sh
        case "$(cat)" in *'"stop"'*) touch stopped; echo '{}'; exit ;; esac
        list='{"terminals":[]}'
        [ -e stopped ] || list='{"terminals":[{"id":"t1","tab":"\(tab.id)","isLive":true,"state":"working","attach":["/bin/cat"]}]}'
        touch listed
        n=0; while [ ! -e release ] && [ $n -lt 100 ]; do n=$((n+1)); sleep 0.05; done
        echo "$list"
        """.write(to: folder.appending(path: "run"), atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: "run").path)
        try choose("slow")
        let runtime = ChatRuntime(tasks: tasks, chats: chats, cli: "todd", environment: environment)
        async let refreshed = Task.detached { try runtime.refresh() }.value
        for _ in 0..<200 where !files.fileExists(atPath: folder.appending(path: "listed").path) { try await Task.sleep(for: .milliseconds(20)) }
        async let halted: Void = Task.detached { try runtime.halt(tab.id) }.value
        try await Task.sleep(for: .milliseconds(300))
        try Data().write(to: folder.appending(path: "release"))
        _ = try await (refreshed, halted)
        try runtime.refresh()
        #expect(try tasks.snapshot()[item.id]?.waiting == nil && chats.tab(tab.id)?.verdict == nil)
    }

    @Test func optionalFeaturesAreCalledOnlyWhenDeclared() throws {
        let placement = TerminalPlugin.Placement(tab: "t", group: .init(id: "g", name: "G"), title: "T")
        func terminal(_ plugin: Plugin) -> TerminalPlugin { TerminalPlugin(plugin: plugin, settings: [:], environment: environment) }
        #expect(try terminal(add("plain")).arrange([placement]))
        #expect(!FileManager.default.fileExists(atPath: paths.plugins.appending(path: "plain/request").path))
        let full = try add("full", "kind: terminal\nterminal: {arrange: true, openLabel: 開く}", response: #"{"isComplete":false}"#)
        #expect(try !terminal(full).arrange([placement]))
        #expect(try request("full")["method"] as? String == "arrange")
        #expect(throws: ToddError.self) { try terminal(full).terminals() }
    }

    @Test func explainsHowToInstallAMissingTool() throws {
        let plugin = try add("other", "kind: terminal\nrequires: [no-such-tool]\nsetup: 入れてください")
        let error = #expect(throws: ToddError.self) { try TerminalPlugin(plugin: plugin, settings: [:], environment: environment).terminals() }
        #expect(error?.message == "no-such-tool コマンドが見つかりません。入れてください")
    }
}

@Suite struct HcPluginTests {
    private func terminal(_ status: String?, turn: Int = 0, program: String = "/usr/bin/env") throws -> Response.Terminal {
        let status = status.map { #"{"state":"\#($0)"}"# } ?? "null"
        let json = #"{"address":"t1","argv":["\#(program)"],"state":"live","status":\#(status),"turn":\#(turn),"labels":{"todd.tab":"a"}}"#
        return HcPlugin.describe(try JSONDecoder().decode(HerdrCore.Terminal.self, from: Data(json.utf8)), hc: "/hc")
    }

    @Test func describesTheTerminal() throws {
        #expect(try terminal("idle").state == "idle")
        #expect(try terminal("idle", turn: 1).state == "done")
        #expect(try terminal("error").state == "done")
        #expect(try terminal("unknown").state == nil)
        #expect(try terminal(nil) == .init(id: "t1", tab: "a", isLive: true, exitCode: nil, wasKilled: false, state: nil, attach: ["/hc", "attach", "t1"]))
        // AIが異常終了し、シェルに置き換わった端末
        #expect(try !terminal(nil, program: "/bin/zsh").isLive)
    }
}
