import Foundation
import Testing
@testable import ToddCore

@Suite struct WorkHookTests {
    let root = URL.temporaryDirectory.appending(path: "todd-hook-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let tasks: TaskStore
    let chats: ChatStore
    let runtime: ChatRuntime
    let environment: [String: String]
    static let name = "example.com/me/app"

    init() throws {
        tasks = try TaskStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        try tasks.prepare()
        chats = try ChatStore(paths: tasks.paths)
        environment = try FakeGhq.install(in: root)
        runtime = ChatRuntime(tasks: tasks, chats: chats, cli: "todd", environment: environment)
    }

    private func git(_ arguments: String...) throws { try FakeGhq.git(arguments) }

    private func addWorktree() throws -> (task: String, path: String) {
        let path = root.appending(path: "src/\(Self.name)").path
        try git("init", "-q", "-b", "main", path)
        try "a\n".write(toFile: path + "/file", atomically: true, encoding: .utf8)
        try git("-C", path, "add", "-A")
        try git("-C", path, "commit", "-q", "-m", "first")
        let item = try tasks.add(title: "実装する", workspaces: [TaskWorkspace(repository: Self.name)])
        return (item.id, try runtime.workspaces.prepare(item.id, repository: Self.name).workspace.path)
    }

    @discardableResult
    private func hook(
        _ name: String, in folder: String, session: String = "s", _ extra: [String: Any] = [:], tab: String? = nil, agent: ChatAgent = .claude,
        environment more: [String: String] = [:], process: AgentProcess? = nil
    ) throws -> String? {
        let input = ["hook_event_name": name, "session_id": session, "cwd": folder].merging(extra) { $1 }
        return try WorkHooks.respond(
            to: JSONSerialization.data(withJSONObject: input), agent: agent, tab: tab, environment: environment.merging(more) { $1 }, process: process,
            paths: { tasks.paths }
        ).map { String(decoding: $0, as: UTF8.self) }
    }

    private func waiting(_ task: String) throws -> WaitingState? {
        try runtime.updateWaiting([:])
        return try tasks.snapshot()[task]?.waiting
    }

    @Test func followsTheAgentsOpenedByTheOwner() throws {
        let (task, path) = try addWorktree()
        try FileManager.default.createDirectory(atPath: path + "/sub", withIntermediateDirectories: true)
        try hook("SessionStart", in: path + "/sub", ["source": "startup"])
        #expect(try chats.sessions().map(\.task) == [task] && chats.sessions()[0].repository == Self.name && waiting(task) == nil)
        try hook("UserPromptSubmit", in: path)
        #expect(try waiting(task) == .ai)
        try hook("PermissionRequest", in: path)
        #expect(try waiting(task) == .owner)
        // 作業場の外へ移っても、同じ会話なら追い続ける。
        try hook("PostToolUse", in: path)
        #expect(try waiting(task) == .ai)
        try hook("Stop", in: root.path)
        #expect(try waiting(task) == .owner && chats.sessions()[0].outcome == .finished)
        try hook("SessionEnd", in: root.path)
        let ended = try chats.sessions()
        #expect(ended.map(\.isOver) == [true])
        try runtime.forget(ended)
        #expect(try chats.sessions().isEmpty && tasks.snapshot()[task]?.waiting == nil)
    }

    @Test func ignoresUnrelatedAgents() throws {
        let (task, path) = try addWorktree()
        let elsewhere = root.appending(path: "elsewhere").path
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try hook("UserPromptSubmit", in: elsewhere)
        // `.todd` を写しても、タスクに記録のない場所では使わない。
        try FileManager.default.copyItem(atPath: path + "/.todd", toPath: elsewhere + "/.todd")
        let owners = try runtime.workspaces.owners(of: [path, elsewhere, "/"])
        #expect(owners[path]?.id == task && owners[elsewhere] == nil && owners["/"] == nil)
        try hook("UserPromptSubmit", in: elsewhere)
        // AIがさらに起動したAI
        try hook("UserPromptSubmit", in: path, process: AgentProcess(id: 1, startedAt: 0, isNested: true))
        try hook("UserPromptSubmit", in: path, agent: .codex, environment: ["CLAUDECODE": "1"])
        try hook("UserPromptSubmit", in: path, session: "--bad")
        #expect(try chats.sessions().isEmpty && waiting(task) == nil)
    }

    @Test func noticesAgentsThatDisappeared() throws {
        let (task, path) = try addWorktree()
        try hook("UserPromptSubmit", in: path, process: AgentProcess(id: Int32.max, startedAt: 1, isNested: false))
        let session = try #require(try chats.sessions().first)
        #expect(session.hasCrashed)
        #expect(try waiting(task) == nil)
        try chats.record(.ai, forSession: "s")
        try tasks.setWaiting(task, .ai)
        #expect(try waiting(task) == .owner)
        try runtime.forget(try chats.sessions())
        #expect(try tasks.snapshot()[task]?.waiting == .owner)
    }

    @Test func followsOnlyTheAgentOfTheTab() throws {
        let (task, path) = try addWorktree()
        let tab = try chats.startWork(task, repository: Self.name, agent: .codex)
        func current() throws -> ChatTab { try #require(try chats.tab(tab.id)) }
        try hook("SessionStart", in: path, session: "one", ["source": "startup"], tab: tab.id, agent: .codex)
        try hook("UserPromptSubmit", in: path, session: "one", tab: tab.id, agent: .codex)
        #expect(try current().session == "one" && current().isWorking && chats.sessions().isEmpty)
        // 作業のAIが起動した別のAIは、環境変数を引き継いでも、タブの状態を変えない。
        try hook("SessionStart", in: path, session: "two", ["source": "startup"], tab: tab.id, agent: .codex)
        try hook("Stop", in: path, session: "two", tab: tab.id, agent: .codex)
        #expect(try current().session == "one" && current().isWorking)
        try hook("SessionStart", in: path, session: "three", ["source": "clear"], tab: tab.id, agent: .codex)
        #expect(try current().session == "three")
        // チャットには引数でhookを渡しているので、登録したhookでは数えない。
        let chat = try chats.open(agent: .claude)
        try hook("UserPromptSubmit", in: path, tab: chat.id)
        #expect(try chats.tab(chat.id)?.hasStarted == false && chats.sessions().isEmpty)
    }

    @Test func remindsToReportOnlyOnce() throws {
        let (task, path) = try addWorktree()
        let reports = WorkReports(tasks: tasks, chats: chats, environment: environment)
        try hook("UserPromptSubmit", in: path)
        // 質問だけの応答では頼まない。
        #expect(try hook("Stop", in: path) == nil)
        try "b\n".write(toFile: path + "/file", atomically: true, encoding: .utf8)
        #expect(try hook("Stop", in: path, ["background_tasks": [["id": "x"]]]) == nil)
        let reminder = try #require(try hook("Stop", in: path))
        #expect(reminder.contains(#""decision":"block""#) && reminder.contains("todd task log \(task)"))
        #expect(try hook("Stop", in: path, ["stop_hook_active": true]) == nil)
        #expect(try hook("Stop", in: path) == nil)

        // 書いたあとでコミットしただけなら、変わったとみなさない。
        try "new\n".write(toFile: path + "/added", atomically: true, encoding: .utf8)
        #expect(try hook("Stop", in: path) != nil)
        try reports.reported(task, tab: nil, folder: path)
        try git("-C", path, "add", "file", "added")
        try git("-C", path, "commit", "-q", "-m", "second")
        #expect(try hook("Stop", in: path) == nil)
        try FileManager.default.removeItem(atPath: path + "/added")
        #expect(try hook("Stop", in: path) != nil)
        try tasks.complete(task)
        #expect(try hook("Stop", in: path) == nil)
    }

    @Test func remindsInFoldersWithoutARepository() throws {
        let item = try tasks.add(title: "調べる"), path = try runtime.workspaces.prepare(item.id, repository: nil).workspace.path
        try hook("SessionStart", in: path)
        #expect(try hook("Stop", in: path) == nil)
        try "x".write(toFile: path + "/memo.md", atomically: true, encoding: .utf8)
        #expect(try hook("Stop", in: path)?.contains("Status --body-file") == true)
    }

    @Test func marksTheWorkspaceAndCleansItWithoutTheIgnoreSetting() throws {
        let (task, path) = try addWorktree()
        #expect(WorkMarker.read(path) == WorkMarker(task: task, repository: Self.name))
        try "x".write(toFile: path + "/new", atomically: true, encoding: .utf8)
        #expect(throws: ToddError.self) { try runtime.clean(task) }
        #expect(throws: ToddError.self) { try runtime.workspaces.remove(task) }
        #expect(WorkMarker.read(path) != nil)
        try FileManager.default.removeItem(atPath: path + "/new")
        try hook("UserPromptSubmit", in: path)
        #expect(throws: ToddError.self) { try runtime.clean(task) }
        try hook("Stop", in: path)
        try runtime.clean(task)
        #expect(try !FileManager.default.fileExists(atPath: path) && chats.sessions().isEmpty)

        // オーナーのファイルは上書きせず、片付けでも消さない。
        let again = try runtime.workspaces.prepare(task, repository: Self.name)
        #expect(again.notice == nil)
        try "mine".write(toFile: again.workspace.path + "/.todd", atomically: true, encoding: .utf8)
        #expect(try runtime.workspaces.prepare(task, repository: Self.name).notice?.contains(".todd") == true)
        #expect(throws: ToddError.self) { try runtime.workspaces.requireClean(task) }
        #expect(try String(contentsOfFile: again.workspace.path + "/.todd", encoding: .utf8) == "mine")
    }

    @Test func notifiesEachStopOnce() throws {
        var tracker = AttentionTracker()
        func update(_ state: AttentionTracker.Observation.State, _ resumes: Int = 0, quiet: Bool = false) -> [Attention] {
            tracker.update([.init(id: "a", state: state, resumes: resumes, isQuiet: quiet)]).map(\.attention)
        }
        // 起動したときに止まっていたものは知らせない。
        #expect(update(.stopped(.finished)).isEmpty && update(.stopped(.finished)).isEmpty)
        #expect(update(.working).isEmpty)
        #expect(update(.stopped(.blocked)) == [.blocked] && update(.stopped(.blocked)).isEmpty)
        #expect(update(.unknown).isEmpty && update(.stopped(.blocked)).isEmpty)
        // 問い合わせの間に動いて、また止まった。
        #expect(update(.stopped(.blocked), 1) == [.blocked])
        #expect(update(.working, 2).isEmpty && update(.stopped(.finished), 2, quiet: true).isEmpty && update(.stopped(.finished), 2).isEmpty)
    }

    /// 終えた会話を再開しても、また動くまでは「応答を終えた」と知らせない。
    @Test func resumedAgentsAreNotFinished() {
        var tracker = AttentionTracker()
        func update(_ state: AttentionTracker.Observation.State, _ resumes: Int) -> [Attention] {
            tracker.update([.init(id: "a", state: state, resumes: resumes, isQuiet: false)]).map(\.attention)
        }
        _ = tracker.update([])
        #expect(update(.stopped(.finished), 2).isEmpty && update(.unknown, 2).isEmpty && update(.stopped(.finished), 2).isEmpty)
        #expect(update(.stopped(.finished), 3) == [.finished] && update(.stopped(.finished), 3).isEmpty)
        tracker.forget("a")
        #expect(update(.stopped(.finished), 3).isEmpty && update(.working, 3).isEmpty && update(.stopped(.finished), 3) == [.finished])
        tracker.forget("a")
        #expect(update(.stopped(.failed), 3) == [.failed])
    }

    @Test func waitsForTheHookBeforeNotifying() throws {
        let item = try tasks.add(title: "a")
        var tab = try chats.startGrill(item.id, agent: .claude)
        func observe(_ state: String) throws -> AttentionTracker.Observation {
            let json = #"{"id":"t1","tab":"\#(tab.id)","isLive":true,"attach":["/bin/cat"],"state":"\#(state)"}"#
            return .init(tab, RunningAgent(try JSONDecoder().decode(TerminalPlugin.Terminal.self, from: Data(json.utf8)), tab: tab), isStuck: false)
        }
        // hookが届いていなければ、端末の状態だけで判断する。
        #expect(try observe("done").state == .stopped(.finished))
        (tab.hasStarted, tab.isWorking) = (true, true)
        #expect(try observe("done").state == .unknown && observe("blocked").state == .stopped(.blocked))
        (tab.isWorking, tab.outcome) = (false, .interrupted)
        #expect(try observe("done").isQuiet)
        tab.outcome = .failed
        #expect(try observe("done").state == .stopped(.failed))
        // 用件を終えて閉じるときと、読む場所を増やして起動し直すときは知らせない。その前の許可待ちは知らせる。
        tab.outcome = .finished
        #expect(try observe("done").isQuiet == false)
        tab.isFinished = true
        #expect(try observe("done").isQuiet && !observe("blocked").isQuiet)
        (tab.isFinished, tab.unreadRepositories) = (false, ["example.com/me/app"])
        #expect(try observe("done").isQuiet)
        // 終わりを宣言せずに止まった作成
        (tab.unreadRepositories, tab.hasFailed) = (nil, true)
        #expect(try observe("done").state == .stopped(.failed))
    }
}
