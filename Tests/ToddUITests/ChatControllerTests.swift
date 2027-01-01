import AppKit
import Foundation
import Testing
@testable import HcPlugin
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
    func addTerminal(_ id: String, executable: String, manifest: String, images: [URL] = []) throws -> Plugin {
        let folder = store.paths.plugins.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try manifest.write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        for source in [products.appending(path: executable)] + images {
            try FileManager.default.copyItem(at: source, to: folder.appending(path: source.lastPathComponent))
        }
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
            # Claude Codeと同じように、端末にも状態を伝える。`reports` がなければ、Codexと同じように伝えない。
            hook() {
                printf '{"hook_event_name":"%s","session_id":"s"}' "$1" | todd hook
                [ -f '\(root.path)/reports' ] || return 0
                case "$1" in SessionStart) printf '\\033]7501;state=idle\\007' ;; Stop) printf '\\033]7501;state=done\\007' ;; UserPromptSubmit) printf '\\033]7501;state=working\\007' ;; esac
            }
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
                stop) hook Stop ;;
                *TODDからの自動の知らせ*) hook UserPromptSubmit; printf 'told\\n' >> '\(root.path)/told' ;;
                *'workspace finish'*) todd workspace finish "$TODD_TASK_ID"; hook PostToolUse; hook Stop ;;
                esac
            done
            """
        // オーナーのリポジトリに触れない `ghq` も置く。
        let source = root.appending(path: "src").path, ghq = bin.appending(path: "ghq")
        try "#!/bin/sh\nif [ \"$1\" = root ]; then echo '\(source)'; else find '\(source)' -maxdepth 4 -name .git 2>/dev/null | sed 's,/.git$,,'; fi\n"
            .write(to: ghq, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ghq.path)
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
        let bundled = URL(filePath: #filePath).appending(path: "../../../Plugins/hc").standardizedFileURL
        try scratch.addTerminal(
            "hc", executable: "hc-plugin", manifest: String(contentsOf: bundled.appending(path: "plugin.yaml"), encoding: .utf8),
            images: [bundled.appending(path: "herdr.svg")]
        )
        try scratch.store.updateConfiguration { $0.terminal = "hc" }
        // 本物のAIより先に、このスクリプトが見つかるようにする。
        let path = "\(bin.path):/usr/bin:/bin:\((TestCore.hc! as NSString).deletingLastPathComponent)"
        let environment = TestCore.environment.merging(["PATH": path]) { $1 }
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            chat: ChatController(tasks: scratch.store, cli: cli, startupLimit: .milliseconds(300), interval: 0.2, loadEnvironment: { environment }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] })
        )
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
        try type(text, to: try #require(tab(kind)))
    }
    private func type(_ text: String, to tab: ChatTab) throws {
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
            return terminal.view.screenText()?.contains("端末の表示") == true
        })
        try type("exit", .resident)
        #expect(await eventually { chat.stopped.values.first == "AIが終了しました(終了コード 3)" })
        chat.reset(resident.id, agent: .claude)
        #expect(await eventually { starts().count == 2 && chat.stopped.isEmpty })
    }

    @Test func terminalKeyAnswersPermissionRequest() async throws {
        await model.start()
        defer { chat.stop() }
        #expect(await eventually { tab(.resident)?.session == "s" })
        try type("ask", .resident)
        #expect(await eventually { tab(.resident)?.needsPermission == true })
        let id = try #require(tab(.resident)?.id)
        let view = try #require(chat.terminal(id)?.view)
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "y", charactersIgnoringModifiers: "y", isARepeat: false, keyCode: 16
        ))
        view.keyDown(with: key)
        #expect(await eventually { tab(.resident)?.needsPermission == false })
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
        model.requestGrill(task)
        #expect(model.grillRequest == task && tab(.grill) == nil)
        model.grillRequest = nil
        chat.startGrill(task.id, agent: .claude, model: "opus", effort: "high", request: "費用も詰める")
        #expect(await eventually { chat.selectedTab?.kind == .grill && chat.selectedTab?.session == "s" })
        #expect(starts().contains { $0.contains("--model opus --effort high") && $0.contains("費用も詰める") })
        // 途中のGrillがあれば、尋ねずに前面に出す。
        chat.select(try #require(tab(.resident)?.id))
        model.requestGrill(task)
        #expect(await eventually { chat.selectedTab?.kind == .grill } && model.grillRequest == nil)
        try type("ask", .grill)
        #expect(await eventually { tab(.grill).map(chat.isBlocked) == true })
        try type("finish", .grill)
        #expect(await eventually { tab(.grill) == nil && chat.selectedTab?.kind == .resident })
    }

    @Test func grillFirstLocatesTheRepositoryInAnotherTerminal() async throws {
        let name = "example.com/me/app", repository = scratch.root.appending(path: "src/\(name)")
        try FileManager.default.createDirectory(at: repository.appending(path: ".git"), withIntermediateDirectories: true)
        await model.start()
        defer { chat.stop() }
        let task = try scratch.store.add(title: "直す")
        chat.startGrill(task.id, agent: .claude, model: "opus", effort: "high", request: "費用も詰める")
        #expect(await eventually { tab(.grill)?.isLocating == true && tab(.grill)?.session == "s" })
        let first = try #require(tab(.grill)), terminal = try #require(chat.agents[first.id]?.id)
        #expect(starts().last?.contains("--model sonnet --effort low") == true && starts().last?.contains("--add-dir") == false)
        try scratch.store.setWorkspace(task.id, repository: name, branch: nil)
        try type("finish", .grill)
        // 同じタブのまま、別の端末と会話で、選んだモデルのGrillが始まる。
        #expect(await eventually { chat.agents[first.id].map { $0.id != terminal && $0.isLive } == true && tab(.grill)?.session == "s" })
        let last = try #require(starts().last)
        #expect(last.contains("--model opus --effort high") && last.contains("--add-dir") && last.contains("todd-grill") && last.contains("費用も詰める"))
        #expect(!last.contains("--resume") && tab(.grill)?.id == first.id && chat.selectedTab?.id == first.id && tab(.grill)?.isLocating == false)
        try type("finish", .grill)
        #expect(await eventually { tab(.grill) == nil })
        #expect(starts().count == 3)
    }

    @Test func grillResumesTheSameConversationToReadAddedRepositories() async throws {
        let name = "example.com/me/reference", repository = scratch.root.appending(path: "src/\(name)")
        await model.start()
        defer { chat.stop() }
        let task = try scratch.store.add(title: "調べる")
        chat.startGrill(task.id, agent: .claude)
        #expect(await eventually { tab(.grill)?.session == "s" && tab(.grill)?.stage == .interviewing })
        let first = try #require(tab(.grill)), terminal = try #require(chat.agents[first.id]?.id)
        try type("say", .grill)
        #expect(await eventually { tab(.grill)?.hasConversation == true })
        try FileManager.default.createDirectory(at: repository.appending(path: ".git"), withIntermediateDirectories: true)
        let chats = try ChatStore(paths: scratch.store.paths)
        _ = try chats.addReferences([(name: name, path: try #require(LocalPath.canonical(repository.path)))], tab: first.id, task: task.id)
        try type("stop", .grill)
        #expect(await eventually { chat.agents[first.id].map { $0.id != terminal && $0.isLive } == true && starts().last?.contains("--resume s") == true })
        #expect(await eventually { starts().joined(separator: "\n").contains("参考リポジトリを読めるようになりました") })
        #expect(starts().joined(separator: "\n").contains("--add-dir \(try #require(LocalPath.canonical(repository.path)))"))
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
        model.startWork(item, repositories: nil, agent: .claude, model: "opus", effort: "high")
        #expect(await eventually { tab(.work)?.session == "s" })
        let folder = try #require(chat.workspaces[item.id]?.first?.path)
        #expect(folder.hasPrefix(scratch.store.paths.workspaces.path) && folder.hasSuffix("_調べる"))
        #expect(starts().contains { $0.contains("_調べる ") && $0.contains("--model opus --effort high") })

        // 作業はチャットの欄に出さず、端末にもつながない。
        #expect(try chat.selectedTab?.kind == .resident && !chat.chats.contains { $0.kind == .work } && chat.terminal(#require(tab(.work)?.id)) == nil)

        try type("say", .work)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .ai })
        chat.clean(item.id)
        #expect(await eventually { model.errorMessage?.contains("作業中") == true })
        try type("ask", .work)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .owner })

        chat.clean(item.id)
        #expect(await eventually { tab(.work) == nil && chat.cleaning.isEmpty })
        // リポジトリを使わないフォルダは残す。
        #expect(FileManager.default.fileExists(atPath: folder))
        #expect(await eventually { model.snapshot?[item.id]?.waiting == nil })
        #expect(chat.selectedTab?.kind == .resident)
    }

    /// PRのマージをAIに伝え、AIが宣言し、オーナーが完了にするまで。
    @Test(arguments: [true, false]) func mergingLeadsToCompletion(reportsState: Bool) async throws {
        if reportsState { try Data().write(to: scratch.root.appending(path: "reports")) }
        let item = try scratch.store.add(title: "PRを出す"), gh = scratch.root.appending(path: "bin/gh"), state = scratch.root.appending(path: "pull")
        try "#!/bin/sh\ncat '\(state.path)'\n".write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        try #"{"state":"MERGED","isDraft":false,"mergedAt":"2099-01-01T00:00:00Z","closedAt":null}"#.write(to: state, atomically: true, encoding: .utf8)
        try scratch.store.addGitHub(item.id, url: "https://github.com/me/app/pull/1")
        let chats = try ChatStore(paths: scratch.store.paths)
        try chats.startWork(item.id, agent: .claude, focus: false)
        await model.start()
        defer { chat.stop() }
        #expect(await eventually { tab(.work)?.session == "s" })
        try type("say", .work)
        #expect(await eventually { tab(.work)?.isWorking == true })
        // マージを調べ終えても、応答を終えるまでは送らない。
        _ = try await chat.checkPullRequest("https://github.com/me/app/pull/1")
        let told = scratch.root.appending(path: "told")
        try await Task.sleep(for: .milliseconds(600))
        #expect(!FileManager.default.fileExists(atPath: told.path) && !model.isCandidate(item))
        try type("stop", .work)
        // 打つ直前の状態が分からないAIには、許可の確認に答えてしまわないように、送らない。
        guard reportsState else {
            #expect(await eventually { tab(.work)?.isWorking == false })
            try await Task.sleep(for: .seconds(4))
            #expect(!FileManager.default.fileExists(atPath: told.path) && model.errorMessage == nil)
            return
        }
        #expect(await eventually { model.isCandidate(item) })
        #expect(model.workAgents(of: item).map(\.status) == ["完了を宣言しました"])
        try await Task.sleep(for: .milliseconds(600))
        #expect(try String(contentsOf: told, encoding: .utf8) == "told\n")

        model.complete(item)
        let review = try #require(model.completion)
        await review.load()
        #expect(review.canClean && review.isCleaning && review.pullStates.values.allSatisfy { if case .known(let pull) = $0 { pull.state == .merged } else { false } })
        #expect(await review.complete())
        #expect(await eventually { model.snapshot?[item.id]?.isDone == true && tab(.work) == nil && chat.agents.count == 1 })
        #expect(model.errorMessage == nil)
    }

    /// Herdr.appの代わりに、呼び出しを記録するだけの `herdr-app` を置く。
    private func addHerdr() throws -> URL {
        let herdr = scratch.root.appending(path: "bin/herdr-app"), calls = scratch.root.appending(path: "herdr")
        try "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(calls.path)'\n[ \"$1\" = ls ] && echo '{\"spaces\":[]}'\nexit 0\n".write(to: herdr, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: herdr.path)
        return calls
    }

    private func labels(_ address: String) throws -> [String: String] {
        try #require(HerdrCore(environment: TestCore.environment.merging(["PATH": (TestCore.hc! as NSString).deletingLastPathComponent]) { $1 })
            .terminals().first { $0.address == address }?.labels)
    }

    @Test func handsWorkToTheOtherAppWithoutNotifying() async throws {
        let calls = try addHerdr()
        func focused() -> Int { ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").components(separatedBy: "do pane.focus").count - 1 }
        var alerts: [ChatAlert] = []
        chat.notify = { alerts.append($0) }
        let item = try scratch.store.add(title: "任せる"), other = try scratch.store.add(title: "裏で")
        await model.start()
        defer { chat.stop() }
        // 画面から始めたときだけ、外のアプリで開く。
        try ChatStore(paths: scratch.store.paths).startWork(other.id, agent: .claude, focus: false)
        #expect(await eventually { chat.workTab(of: other.id)?.session == "s" })
        #expect(focused() == 0 && model.startLabel == "Start with Herdr" && chat.openLabel == "Open with Herdr")
        #expect(chat.terminalTool.flatMap(PluginIcon.logo) != nil)
        model.startWork(item, repositories: nil, agent: .claude, model: nil, effort: nil)
        #expect(await eventually { focused() == 1 && chat.workTab(of: item.id)?.session == "s" })
        let work = try #require(chat.workTab(of: item.id))
        try type("say", to: work)
        #expect(await eventually { chat.agents[work.id]?.state == .working && chat.workingTasks == [item.id] })
        try type("ask", to: work)
        #expect(await eventually { chat.agents[work.id]?.state == .blocked && chat.workingTasks.isEmpty })
        #expect(model.workAgents(of: item).map(\.status) == ["許可か回答を待っています"])

        // 止まったら、理由を示し、会話の続きから再開できる。
        try type("crash", to: work)
        #expect(await eventually { chat.stopped[work.id] != nil && model.workAgents(of: item).first?.canResume == true })
        chat.resume(work.id)
        #expect(await eventually { chat.agents[work.id]?.isLive == true && starts().last?.contains("--resume s") == true })
        #expect(!alerts.contains { $0.id == work.id } && focused() == 1)
    }

    @Test func notifiesWhenAChatStops() async throws {
        var alerts: [ChatAlert] = [], isInFront = false
        chat.notify = { alerts.append($0) }
        chat.isInFront = { isInFront }
        let item = try scratch.store.add(title: "決める")
        await model.start()
        defer { chat.stop() }
        chat.startGrill(item.id, agent: .claude)
        #expect(await eventually { chat.selectedTab?.kind == .grill && chat.selectedTab?.session == "s" })
        let grill = try #require(tab(.grill))
        func work() async throws {
            try type("say", to: grill)
            #expect(await eventually { chat.agents[grill.id]?.state == .working })
            // 起動時の確認を待つ時間を、テストでは短くしている。その間に出た知らせは数えない。
            alerts = []
        }
        try await work()
        try type("ask", to: grill)
        #expect(await eventually { alerts.map(\.attention) == [.blocked] })
        #expect(alerts.first?.task == item.id && alerts.first?.message == "Grill: Claude Codeが回答か許可を待っています")
        try await work()
        try type("stop", to: grill)
        #expect(await eventually { alerts.map(\.attention) == [.finished] })

        // 見ているタブのことは知らせず、ほかのタブを見ていれば知らせる。
        isInFront = true
        try await work()
        try type("ask", to: grill)
        #expect(await eventually { chat.agents[grill.id]?.state == .blocked })
        try await Task.sleep(for: .milliseconds(600))
        #expect(alerts.isEmpty)
        chat.select(try #require(tab(.resident)?.id))
        try await work()
        try type("ask", to: grill)
        #expect(await eventually { alerts.map(\.attention) == [.blocked] })

        // 通知を押すと、タスクとタブを表示する。
        model.openChat(grill.id, of: item.id)
        #expect(model.selection == .task(item.id) && chat.selection == grill.id)

        isInFront = false
        try await work()
        try type("finish", to: grill)
        #expect(await eventually { tab(.grill) == nil })
        #expect(alerts.isEmpty)

        try type("say", .resident)
        #expect(await eventually { tab(.resident)?.hasConversation == true })
        try type("crash", .resident)
        #expect(await eventually { alerts.map(\.attention) == [.failed] && alerts.first?.task == nil })
    }

    @Test func keepsChatsOutOfHerdr() async throws {
        let calls = try addHerdr()
        let item = try scratch.store.add(title: "並べる")
        await model.start()
        defer { chat.stop() }
        model.startWork(item, repositories: nil, agent: .claude, model: nil, effort: nil)
        #expect(await eventually { tab(.work)?.session == "s" && tab(.resident)?.session == "s" })
        let resident = try #require(tab(.resident)), address = try #require(chat.agents[resident.id]?.id)
        #expect(try labels(address) == ["todd.tab": resident.id])
        #expect(try labels(#require(tab(.work).flatMap { chat.agents[$0.id]?.id }))["herdr.space"] == "todd-\(item.id)")
        // 以前の版が並べたチャットは、動かしたまま外す。
        try hc("label", address, "herdr.space=todd", "herdr.tab=todd-\(resident.id)", "todd.name=TODD / Claude Code", "where=TODD")
        #expect(await eventually { (try? labels(address))?["herdr.space"] == nil && (try? labels(address))?["todd.name"] == nil })
        #expect(try String(contentsOf: calls, encoding: .utf8).contains("do terminal.park {\"terminal\":\"\(address)\"}"))
        #expect(chat.agents[resident.id]?.id == address && chat.agents[resident.id]?.isLive == true)
    }

    @Test func choosesTheAgentForEachConversation() async throws {
        let bin = scratch.root.appending(path: "bin")
        try FileManager.default.copyItem(at: bin.appending(path: "claude"), to: bin.appending(path: "codex"))
        let item = try scratch.store.add(title: "比べる")
        await model.start()
        defer { chat.stop() }
        // 既定のAIがClaude Codeでも、Codexのチャットを追加できる。やり直しても変わらない。
        chat.open(agent: .codex)
        #expect(await eventually { tab(.manual)?.agent == .codex && tab(.manual)?.session == "s" })
        #expect(model.agentForNewConversation(in: try #require(tab(.manual))) == .codex)
        #expect(model.agentForNewConversation(in: try #require(tab(.resident))) == .claude)

        model.startWork(item, repositories: nil, agent: .claude, model: "opus", effort: nil)
        #expect(await eventually { tab(.work)?.session == "s" })
        try type("exit", .work)
        #expect(await eventually { !chat.stopped.isEmpty })
        // 止まった作業は、別のAIでも始められる。前のAI向けのモデル名は渡さない。
        model.requestStart(item, only: .some(nil))
        #expect(model.startRequest?.agent == .claude)
        model.startWork(item, repositories: nil, agent: .codex, model: nil, effort: nil)
        #expect(await eventually { tab(.work)?.agent == .codex && tab(.work)?.session == "s" && chat.stopped.isEmpty })
        #expect(tab(.work)?.model == nil)
        #expect(starts().last?.contains("_比べる --no-daemon") == true && starts().last?.contains("opus") == false)
    }

    @Test func everyTabButTheResidentCanBeClosed() async throws {
        let item = try scratch.store.add(title: "買う")
        await model.start()
        defer { chat.stop() }
        model.startWork(item, repositories: nil, agent: .claude, model: nil, effort: nil)
        #expect(await eventually { tab(.work)?.session == "s" })
        try type("ask", .work)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .owner })
        chat.close(try #require(tab(.work)?.id))
        #expect(await eventually { tab(.work) == nil && chat.selectedTab?.kind == .resident })
        // 作業場は残り、もう一度始められる。
        #expect(await eventually { model.snapshot?[item.id]?.waiting == nil })
        #expect(chat.workspaces[item.id] != nil)
        model.startWork(item, repositories: nil, agent: .claude, model: nil, effort: nil)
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

    @Test func eachRepositoryHasItsOwnAgent() async throws {
        let names = ["example.com/me/app", "example.com/me/web"]
        for name in names {
            let path = scratch.root.appending(path: "src/\(name)").path
            for arguments in [["init", "-q", path], ["-C", path, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "a"]] {
                let git = try Process.run(URL(filePath: "/usr/bin/git"), arguments: arguments)
                git.waitUntilExit()
                try #require(git.terminationStatus == 0)
            }
        }
        let herdr = scratch.root.appending(path: "bin/herdr-app"), root = scratch.root.resolvingSymlinksInPath().path
        try """
            #!/bin/sh
            printf '%s\\n' "$*" >> '\(root)/herdr'
            [ "$1" = ls ] && echo '{"spaces":[{"folder":"\(root)/src/\(names[1])","machine":null}]}'
            exit 0
            """.write(to: herdr, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: herdr.path)
        let item = try scratch.store.add(title: "両方")
        await model.start()
        defer { chat.stop() }
        model.startWork(item, repositories: names.map { ($0, "login") } + [("example.com/me/none", nil)], agent: .claude, model: nil, effort: nil)
        func work(_ name: String) -> ChatTab? { chat.workTab(of: item.id, repository: name) }
        #expect(await eventually { names.allSatisfy { work($0)?.session == "s" } })
        #expect(await eventually { chat.workspaces[item.id]?.compactMap(\.repository).sorted() == names })
        for name in names { #expect(starts().contains { $0.contains("/\(name)/login --settings") && $0.contains("--repository \(name)") }) }
        // Herdr.appでは、作業場ごとのスペースを、もとのリポジトリのスペースの下に並べる。すでにあれば作らない。
        let spaces = Set(names.compactMap { work($0).flatMap { chat.agents[$0.id]?.id } })
        #expect(spaces.count == 2)
        for address in spaces { try hc("label", address, "where=shown") }
        func created(_ name: String) -> Int {
            ((try? String(contentsOf: scratch.root.appending(path: "herdr"), encoding: .utf8)) ?? "").split(separator: "\n")
                .filter { $0.hasPrefix("do space.new") && $0.replacing("\\/", with: "/").contains("/src/\(name)\"") }.count
        }
        #expect(await eventually { created(names[0]) >= 1 })
        #expect(created(names[1]) == 0)
        // ghqにないリポジトリでは始まらず、ほかの作業は止めない。
        #expect(await eventually { work("example.com/me/none").flatMap { chat.stopped[$0.id] }?.contains("ghqにない") == true })
        chat.close(try #require(work("example.com/me/none")?.id))

        let app = try #require(work(names[0])), web = try #require(work(names[1]))
        for tab in [app, web] { try type("say", to: tab) }
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .ai && [app, web].allSatisfy { chat.agents[$0.id]?.state == .working } })
        try type("ask", to: app)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .owner })
        // 止まったAIを閉じると、残りのAIに合わせる。
        chat.close(app.id)
        #expect(await eventually { work(names[0]) == nil && model.snapshot?[item.id]?.waiting == .ai })
        try type("ask", to: web)
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .owner })
        chat.clean(item.id)
        #expect(await eventually { chat.workspaces[item.id] == nil && work(names[1]) == nil && chat.cleaning.isEmpty })
        #expect(model.snapshot?[item.id]?.workspaces.map(\.branch) == ["login", "login", nil])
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
        try scratch.addSampleTerminal("first")
        try scratch.addSampleTerminal("second")
        // 選んだツールがなければ、AIを起動しない。
        try scratch.store.updateConfiguration { $0.terminal = "missing" }
        #expect(await eventually { chat.unavailable?.contains("missing") == true } && chat.agents.isEmpty)
        try scratch.store.updateConfiguration { $0.terminal = "first" }
        #expect(await eventually { chat.selectedTab?.session == "s" && chat.unavailable == nil })
        let resident = try #require(chat.selectedTab)
        #expect(chat.openLabel == nil)
        #expect(await eventually {
            guard let view = chat.terminal(resident.id)?.view else { return false }
            return view.screenText()?.contains("端末の表示") == true
        })

        let item = try scratch.store.add(title: "調べる")
        chat.startWork(item.id, agent: .claude, model: nil, effort: nil)
        #expect(await eventually { chat.workTab(of: item.id)?.session == "s" })
        let work = try #require(chat.workTab(of: item.id))
        try say("say", work, "first")
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .ai })
        try say("say", resident, "first")
        #expect(await eventually { chat.tabs.allSatisfy(\.hasConversation) })

        chat.requestSwitch(to: "second")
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

    /// 選んであったツールを取り込むとすぐに使い始め、使用中のものを更新しても、AIは動き続ける。
    @Test func usesTheInstalledToolAndKeepsAgentsWhenItIsUpdated() async throws {
        try scratch.addSampleTerminal("first")
        let source = scratch.root.appending(path: "work/first"), installer = PluginInstaller(tasks: scratch.store)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: scratch.store.paths.plugins.appending(path: "first"), to: source)
        // このテスト用のツールは状態をフォルダの中に書くので、更新で消えないように外に置く。
        let state = scratch.root.appending(path: "state", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source.appending(path: "state"), withDestinationURL: state)
        try scratch.store.updateConfiguration { $0.terminal = "first" }
        await model.start()
        #expect(chat.unavailable?.contains("first") == true)

        let first = try #require(installer.candidates(in: source).first)
        #expect(first.notice != nil)
        await model.install([first])
        #expect(await eventually { chat.unavailable == nil && chat.agents.values.contains(where: \.isLive) })
        let resident = try #require(chat.selectedTab), agent = try #require(chat.agents[resident.id]?.id)
        #expect(throws: ToddError.self) { try installer.remove("first") }

        let manifest = source.appending(path: "plugin.yaml")
        try String(contentsOf: manifest, encoding: .utf8).replacing("version: '1'", with: "version: '2'").write(to: manifest, atomically: true, encoding: .utf8)
        await model.install(try installer.candidates(in: source))
        #expect(chat.terminalPlugins.first?.displayVersion == "2")
        // つなぎ直したあとの問い合わせでも、同じAIが見つかる。
        for _ in 0..<3 { await chat.sync() }
        #expect(await eventually { chat.agents[resident.id]?.id == agent && chat.agents[resident.id]?.isLive == true })
        try await Task.sleep(for: .seconds(1))
        await chat.sync()
        #expect(chat.agents[resident.id]?.id == agent && chat.stopped.isEmpty && model.errorMessage == nil)
        chat.stop()
        for id in chat.tabs.map(\.id) { try scratch.runtimeStop(id) }
    }

    /// ほかのMacでの選択は、動いているAIがあれば確認してから使い、なければすぐに使う。
    @Test func followsTheToolChosenOnAnotherMac() async throws {
        for id in ["first", "second", "third"] { try scratch.addSampleTerminal(id) }
        let other = try TaskStore(paths: ToddPaths(dataRoot: scratch.store.paths.dataRoot, localRoot: scratch.root.appending(path: "other")))
        try other.updateConfiguration { $0.terminal = "first" }
        await model.start()
        #expect(await eventually { chat.agents.count == 1 && chat.terminalPlugin == "first" })
        let resident = try #require(chat.tabs.first), agent = try #require(chat.agents[resident.id]?.id)

        try other.updateConfiguration { $0.terminal = "second" }
        #expect(await eventually { chat.switchRequest?.plugin == "second" && chat.switchRequest?.running == ["Claude Code"] })
        // 見送ったら、同じ内容では尋ねず、いまのツールを使い続ける。
        chat.dismissSwitch()
        try await Task.sleep(for: .milliseconds(800))
        #expect(chat.switchRequest == nil && chat.pendingTerminal?.plugin == "second")
        #expect(chat.terminalPlugin == "first" && chat.agents[resident.id]?.id == agent)

        try other.updateConfiguration { $0.terminal = "third" }
        #expect(await eventually { chat.switchRequest?.plugin == "third" })
        chat.confirmSwitch(try #require(chat.switchRequest))
        #expect(await eventually { chat.terminalPlugin == "third" && chat.agents[resident.id]?.isLive == true })
        #expect(kill(try #require(pid_t(agent)), 0) != 0 && chat.pendingTerminal == nil && chat.switchRequest == nil)

        // アプリを閉じている間にAIが終わっていれば、次の起動では尋ねずに切り替える。
        chat.stop()
        try scratch.runtimeStop(resident.id)
        try other.updateConfiguration { $0.terminal = "second" }
        await chat.start(agent: .claude)
        #expect(await eventually { chat.terminalPlugin == "second" && chat.agents[resident.id]?.isLive == true })
        #expect(chat.switchRequest == nil && model.errorMessage == nil)
        chat.stop()
        try scratch.runtimeStop(resident.id)
    }
}

extension Scratch {
    func runtimeStop(_ tab: String) throws {
        try TerminalSelection(tasks: store).load(environment: ["PATH": "/usr/bin:/bin"]).stop(tab)
    }
}
