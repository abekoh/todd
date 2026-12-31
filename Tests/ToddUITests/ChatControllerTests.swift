import AppKit
import Foundation
import Testing
@testable import ToddCore
@testable import ToddUI

/// テスト専用のhc。オーナーの端末には触れず、テストが終わったら止める。
enum TestCore {
    static let hc = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/hc" }
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    // ソケットのパスには長さの制限があるので、短い場所に置く。
    static let root = "/tmp/todd-hc-\(getpid())"
    static let environment: [String: String] = {
        atexit {
            let process = Process()
            process.executableURL = URL(filePath: TestCore.hc!)
            process.arguments = ["server", "stop"]
            process.environment = TestCore.environment
            process.standardOutput = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
            try? FileManager.default.removeItem(atPath: TestCore.root)
        }
        return [
            "HC_SESSION": "todd-test", "XDG_STATE_HOME": root + "/s", "XDG_CONFIG_HOME": root + "/c", "XDG_RUNTIME_DIR": root + "/r",
            // オーナーが開いているHerdrの窓に触れない。
            "HERDR_APP_HOME": root + "/app",
            "HOME": NSHomeDirectory(), "TERM": "xterm-256color", "LANG": "ja_JP.UTF-8",
        ]
    }()
}

private final class Marker {}

/// ビルドした実行ファイルの場所
private var products: URL { Bundle(for: Marker.self).bundleURL.deletingLastPathComponent() }

extension Scratch {
    /// 端末のプラグインを追加する。
    @discardableResult
    func addTerminal(_ id: String, executable: String, manifest: String) throws -> Plugin {
        let folder = store.paths.plugins.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try manifest.write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(at: products.appending(path: executable), to: folder.appending(path: executable))
        return try #require(PluginCatalog(paths: store.paths)[id])
    }

    @discardableResult
    func addSampleTerminal(_ id: String) throws -> Plugin {
        try addTerminal(id, executable: "SampleTerminal", manifest: """
            id: \(id)
            name: \(id)
            version: '1'
            protocolVersion: 1
            kind: terminal
            icon: terminal
            executable: ./SampleTerminal
            """)
    }

    /// 本物のAIより先に見つかる、偽の `claude` を置く。
    func addAgent() throws -> URL {
        let bin = root.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            hook() { printf '{"hook_event_name":"%s","session_id":"s"}' "$1" | todd hook; }
            # 指示文は長いので記録しない。
            line="start $PWD"; skip=
            for argument in "$@"; do
                if [ -n "$skip" ]; then skip=; continue; fi
                if [ "$argument" = --append-system-prompt ]; then skip=1; continue; fi
                line="$line $argument"
            done
            line=$(printf '%s' "$line" | tr '\\n' ' ')
            # シェルは長い行を分けて書くので、そのまま追記すると、同時に動くほかのAIの行と混ざる。
            printf '%s\\n' "$line" > '\(root.path)/log'.$$
            cat '\(root.path)/log'.$$ >> '\(root.path)/log'
            printf '端末の表示\\n'
            case "$*" in *信頼*) read -r answer ;; esac
            hook SessionStart
            case "$*" in
            *todd-draft*失敗*) hook UserPromptSubmit; hook Stop ;;
            *todd-draft*) hook UserPromptSubmit; todd draft finish "$TODD_TASK_ID"; hook Stop ;;
            esac
            while read -r line; do
                case "$line" in
                exit) exit 3 ;;
                crash) kill -9 $$ ;;
                finish) todd grill finish "$TODD_TASK_ID"; hook Stop ;;
                ask) hook PermissionRequest ;;
                say) hook UserPromptSubmit ;;
                esac
            done
            """
        let executable = bin.appending(path: "claude")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return bin
    }
}

/// AIの代わりに、受け取った引数を記録し、本物と同じように `todd` とhookを呼ぶシェルスクリプトを動かす。
@MainActor
@Suite(.serialized, .enabled(if: TestCore.hc != nil, "hcがインストールされていない")) struct ChatControllerTests {
    let scratch: Scratch
    let model: AppModel
    var chat: ChatController { model.chat }
    var log: URL { scratch.root.appending(path: "log") }

    init() throws {
        let scratch = try Scratch()
        self.scratch = scratch
        let bin = try scratch.addAgent(), cli = products.appending(path: "todd").path
        let manifest = try String(contentsOf: URL(filePath: #filePath).appending(path: "../../../Plugins/hc/plugin.yaml").standardizedFileURL, encoding: .utf8)
        try TerminalSelection(paths: scratch.store.paths).choose(scratch.addTerminal("hc", executable: "hc-plugin", manifest: manifest), nil)
        // 本物のAIより先に、このスクリプトが見つかるようにする。
        let path = "\(bin.path):/usr/bin:/bin:\((TestCore.hc! as NSString).deletingLastPathComponent)"
        let environment = TestCore.environment.merging(["PATH": path]) { $1 }
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            chat: ChatController(tasks: scratch.store, cli: cli, startupLimit: .milliseconds(300), interval: 0.2, loadEnvironment: { environment }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] })
        )
    }

    @Test func doesNotGiveTheClipboardToTheTerminal() throws {
        let view = ChatTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let delegate = try #require(view.terminalDelegate)
        #expect(delegate !== view)
        #expect(delegate.clipboardRead(source: view) == nil)
        let before = NSPasteboard.general.changeCount
        delegate.clipboardCopy(source: view, content: Data("すり替え".utf8))
        #expect(NSPasteboard.general.changeCount == before)
    }

    @Test func doesNotStartCodexWithCommandsFromTheSharedFolder() async throws {
        let folder = scratch.store.paths.dataRoot.appending(path: ".codex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: scratch.root.appending(path: "bin/claude"), to: scratch.root.appending(path: "bin/codex"))
        await model.start()
        chat.open(agent: .codex)
        #expect(await eventually { tab(.manual).flatMap { chat.stopped[$0.id] }?.contains(".codex") == true })
        #expect(await eventually { !starts().isEmpty })
        #expect(starts().count == 1)
        chat.stop()
    }

    private func tab(_ kind: ChatTab.Kind) -> ChatTab? { chat.tabs.first { $0.kind == kind } }
    private func type(_ text: String, _ kind: ChatTab.Kind) throws {
        let tab = try #require(tab(kind))
        // 画面につないでいないタブにも入力できるように、hcに送る。
        let agent = try #require(chat.agents[tab.id])
        try hc("send", "--force", agent.id, text)
    }
    private func hc(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: TestCore.hc!)
        process.arguments = arguments
        process.environment = TestCore.environment
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
    private func starts() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.hasPrefix("start") }.map(String.init)
    }

    @Test func residentChatRunsAndCanRestart() async throws {
        await model.start()
        defer { chat.stop() }
        #expect(await eventually { chat.selectedTab?.kind == .resident && chat.selectedTab?.session == "s" })
        let resident = try #require(tab(.resident))
        #expect(await eventually { chat.terminal(resident.id) != nil })
        let terminal = try #require(chat.terminal(resident.id))
        #expect(await eventually {
            terminal.view.selectAll(nil)
            return terminal.view.getSelection()?.contains("端末の表示") == true
        })
        try type("exit", .resident)
        #expect(await eventually { chat.stopped.values.first == "AIが終了しました(終了コード 3)" })
        chat.reset(resident.id, agent: .claude)
        #expect(await eventually { starts().count == 2 && chat.stopped.isEmpty })
    }

    @Test func draftClosesOnSuccessAndStaysOnFailure() async throws {
        await model.start()
        defer { chat.stop() }
        model.addTask(title: "", parent: nil, request: "仕様を調べる\n詳しく", assist: .draft)
        #expect(await eventually { model.selectedTask?.title == "仕様を調べる" })
        #expect(await eventually { starts().contains { $0.contains("todd-draft") } && tab(.draft) == nil })
        #expect(chat.selectedTab?.kind == .resident)

        model.addTask(title: "二つ目", parent: nil, request: "失敗", assist: .draft)
        #expect(await eventually { chat.draftStates.values.first == .failed })
        let task = try #require(model.selectedTask?.id)
        #expect(chat.draftStates[task] == .failed)
        // やり直すと、前回の依頼がもう一度渡る。
        let failed = try #require(tab(.draft)?.id)
        chat.startDraft(task, agent: .claude)
        #expect(await eventually { tab(.draft).map { $0.id != failed && $0.hasFailed } == true })
    }

    @Test func showsWhenTheAgentAsksBeforeStarting() async throws {
        await model.start()
        defer { chat.stop() }
        model.addTask(title: "確認", parent: nil, request: "信頼", assist: .draft)
        #expect(await eventually { tab(.draft).map(chat.isWaitingToStart) == true })
        #expect(chat.selectedTab.map(chat.isWaitingToStart) == false)
        try type("yes", .draft)
        #expect(await eventually { tab(.draft) == nil })
    }

    @Test func grillOpensInFrontAndClosesWhenFinished() async throws {
        await model.start()
        defer { chat.stop() }
        let task = try scratch.store.add(title: "決める")
        chat.startGrill(task.id, agent: .claude)
        #expect(await eventually { chat.selectedTab?.kind == .grill && chat.selectedTab?.session == "s" })
        try type("ask", .grill)
        #expect(await eventually { tab(.grill).map(chat.isBlocked) == true })
        try type("finish", .grill)
        #expect(await eventually { tab(.grill) == nil && chat.selectedTab?.kind == .resident })
    }

    @Test func conversationsResumeInTheNextLaunch() async throws {
        await model.start()
        #expect(await eventually { chat.selectedTab?.session == "s" })
        try type("say", .resident)
        #expect(await eventually { tab(.resident)?.hasConversation == true })
        let address = try #require(chat.agents.values.first?.id), count = starts().count
        // アプリを終了しても、AIは動き続ける。
        chat.stop()
        await chat.start(agent: .claude)
        #expect(await eventually { chat.agents.values.first?.id == address && !chat.agents.isEmpty })
        #expect(starts().count == count)

        // Macの再起動などでAIも止まっていたら、会話の続きから始める。
        chat.stop()
        try hc("kill", address)
        try hc("rm", address)
        await chat.start(agent: .claude)
        defer { chat.stop() }
        #expect(await eventually { starts().count == count + 1 && starts().last?.hasSuffix("--resume s") == true })
    }

    /// Herdr.appに表示した端末は、AIが異常終了するとシェルに置き換わる。
    @Test func noticesWhenAShellReplacedTheAgent() async throws {
        await model.start()
        defer { chat.stop() }
        #expect(await eventually { chat.selectedTab?.session == "s" })
        try type("say", .resident)
        #expect(await eventually { tab(.resident)?.hasConversation == true })
        let address = try #require(chat.agents.values.first?.id)
        try hc("keep", address)
        try type("crash", .resident)
        #expect(await eventually { !chat.stopped.isEmpty })
        chat.resume(try #require(tab(.resident)?.id))
        #expect(await eventually { starts().last?.contains("--resume s") == true && chat.stopped.isEmpty })
    }

    @Test func eachTaskIsWorkedOnInItsOwnWorkspace() async throws {
        let item = try scratch.store.add(title: "調べる")
        await model.start()
        defer { chat.stop() }
        model.requestStart(item)
        #expect(model.startRequest?.item == item && chat.workTab(of: item.id) == nil)
        model.startWork(item, repository: nil, model: "opus", effort: "high")
        #expect(await eventually { chat.selectedTab?.kind == .work && chat.selectedTab?.session == "s" })
        let folder = scratch.store.paths.workFolder(item.id).path
        #expect(starts().contains { $0.contains("/work/\(item.id) --model opus --effort high") })
        #expect(chat.workspaces[item.id]?.path == folder)

        try type("say", .work)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .ai })
        chat.clean(item.id)
        #expect(await eventually { model.errorMessage?.contains("作業中") == true })
        try type("ask", .work)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .owner })

        chat.clean(item.id)
        #expect(await eventually { tab(.work) == nil && chat.workspaces.isEmpty && chat.cleaning.isEmpty })
        #expect(await eventually { model.snapshot?[item.id]?.waiting == nil })
        #expect(chat.selectedTab?.kind == .resident)
    }

    @Test func everyTabButTheResidentCanBeClosed() async throws {
        let item = try scratch.store.add(title: "買う")
        await model.start()
        defer { chat.stop() }
        model.startWork(item, repository: nil, model: nil, effort: nil)
        #expect(await eventually { chat.selectedTab?.kind == .work && chat.selectedTab?.session == "s" })
        try type("ask", .work)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .owner })
        chat.close(try #require(tab(.work)?.id))
        #expect(await eventually { tab(.work) == nil && chat.selectedTab?.kind == .resident })
        // 作業場は残り、もう一度始められる。
        #expect(await eventually { model.snapshot?[item.id]?.waiting == nil })
        #expect(chat.workspaces[item.id] != nil)
        model.startWork(item, repository: nil, model: nil, effort: nil)
        #expect(await eventually { tab(.work)?.session == "s" })

        // AIが止まったタブも閉じられる。
        try type("exit", .work)
        #expect(await eventually { !chat.stopped.isEmpty })
        chat.close(try #require(tab(.work)?.id))
        #expect(await eventually { tab(.work) == nil })

        // 書き終えた作成のタブは、見ている間も閉じられる。
        model.addTask(title: "書く", parent: nil, request: "信頼", assist: .draft)
        #expect(await eventually { tab(.draft).map { chat.agents[$0.id] != nil } == true })
        chat.select(try #require(tab(.draft)?.id))
        try type("yes", .draft)
        #expect(await eventually { tab(.draft)?.wantsClose == true })
        chat.close(try #require(tab(.draft)?.id))
        #expect(await eventually { tab(.draft) == nil })
    }

    @Test func asksForTheRepositoryAgainWhenItIsNotApproved() async throws {
        let repository = scratch.root.appending(path: "repo", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: repository.appending(path: ".git"), withIntermediateDirectories: true)
        let parent = try scratch.store.add(title: "親", repository: repository.path)
        let child = try scratch.store.add(title: "子", to: .parent(parent.id))
        await model.start()
        defer { chat.stop() }
        model.requestStart(child)
        // 書かれているだけの場所は、欄に入れずに示す。
        #expect(model.startRequest?.repository == nil && model.startRequest?.suggestion == repository.path)
        // 記録だけを書き換えても、認めていないリポジトリでは始まらない。
        chat.startWork(parent.id, agent: .claude, model: nil, effort: nil)
        #expect(await eventually { tab(.work).flatMap { chat.stopped[$0.id] }?.contains("確認していないリポジトリ") == true })
        #expect(chat.workspaces.isEmpty)
        model.startWork(parent, repository: nil, model: nil, effort: nil)
        #expect(await eventually { chat.workspaces[parent.id] != nil && tab(.work)?.session == "s" })
    }

    @Test func anotherAppCannotRunTheSameChats() async throws {
        let claim = try ChatStore(paths: scratch.store.paths).claimApp()
        await model.start()
        #expect(chat.unavailable != nil && chat.tabs.isEmpty)
        withExtendedLifetime(claim) {}
    }
}

/// 本体がhcに依存していないことを、hcのない環境と、必須の機能だけを持つプラグインで確かめる。
@MainActor
@Suite(.serialized) struct OtherTerminalTests {
    let scratch: Scratch
    let model: AppModel
    var chat: ChatController { model.chat }

    init() throws {
        scratch = try Scratch()
        let bin = try scratch.addAgent()
        let environment = ["PATH": "\(bin.path):/usr/bin:/bin", "HOME": NSHomeDirectory(), "TERM": "xterm-256color", "LANG": "ja_JP.UTF-8"]
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            chat: ChatController(
                tasks: scratch.store, cli: products.appending(path: "todd").path, startupLimit: .milliseconds(300), interval: 0.2,
                loadEnvironment: { environment }
            ),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] })
        )
    }

    private func say(_ text: String, _ tab: ChatTab, _ plugin: String) throws {
        let input = scratch.store.paths.plugins.appending(path: "\(plugin)/state/\(tab.id).in")
        let handle = try FileHandle(forWritingTo: input)
        try handle.write(contentsOf: Data("\(text)\n".utf8))
        try handle.close()
    }

    @Test func runsWithoutHcAndSwitchesToAnotherTool() async throws {
        #expect(await { await model.start(); return chat.unavailable }()?.contains("hc") == true)
        let first = try scratch.addSampleTerminal("first"), second = try scratch.addSampleTerminal("second")
        try TerminalSelection(paths: scratch.store.paths).choose(first, nil)
        #expect(await eventually { chat.selectedTab?.session == "s" && chat.unavailable == nil })
        let resident = try #require(chat.selectedTab)
        #expect(chat.openLabel == nil)
        #expect(await eventually {
            guard let view = chat.terminal(resident.id)?.view else { return false }
            view.selectAll(nil)
            return view.getSelection()?.contains("端末の表示") == true
        })

        let item = try scratch.store.add(title: "調べる")
        chat.startWork(item.id, agent: .claude, model: nil, effort: nil)
        #expect(await eventually { chat.workTab(of: item.id)?.session == "s" })
        let work = try #require(chat.workTab(of: item.id))
        try say("say", work, "first")
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .ai })
        try say("say", resident, "first")
        #expect(await eventually { chat.tabs.allSatisfy(\.hasConversation) })

        chat.requestSwitch(to: second, nil)
        #expect(await eventually { chat.switchRequest?.running == ["Claude Code", "作業: 調べる"] })
        let old = chat.agents.values.compactMap { pid_t($0.id) }
        chat.confirmSwitch(try #require(chat.switchRequest))
        #expect(await eventually { chat.agents[resident.id].map { !old.contains(pid_t($0.id)!) } == true })
        #expect(chat.terminalPlugin == "second" && old.count == 2 && old.allSatisfy { kill($0, 0) != 0 })
        // 常駐チャットは会話の続きから始まり、作業は再開を待つ。
        let log = scratch.root.appending(path: "log")
        #expect(await eventually { (try? String(contentsOf: log, encoding: .utf8))?.hasSuffix("--resume s\n") == true })
        #expect(chat.stopped[work.id] != nil && chat.workspaces[item.id] != nil)
        chat.resume(work.id)
        #expect(await eventually { chat.agents[work.id]?.isLive == true && chat.stopped.isEmpty })
        chat.stop()
        for id in chat.tabs.map(\.id) { try scratch.runtimeStop(id) }
    }
}

extension Scratch {
    func runtimeStop(_ tab: String) throws {
        try TerminalSelection(paths: store.paths).load(environment: ["PATH": "/usr/bin:/bin"]).stop(tab)
    }
}
