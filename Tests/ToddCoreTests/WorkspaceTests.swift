import Foundation
import Testing
@testable import ToddCore

@Suite struct WorkspaceTests {
    let root = URL.temporaryDirectory.appending(path: "todd-workspace-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let tasks: TaskStore
    let chats: ChatStore
    let runtime: ChatRuntime
    var workspaces: Workspaces { runtime.workspaces }
    var repository: String { root.appending(path: "repo").path }

    init() throws {
        tasks = try TaskStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        try tasks.prepare()
        chats = try ChatStore(paths: tasks.paths)
        runtime = ChatRuntime(tasks: tasks, chats: chats, cli: "todd", environment: ["PATH": "/usr/bin:/bin", "HOME": root.path, "GIT_DIR": "/nowhere"])
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let result = try Command.run(
            "/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments,
            environment: ProcessInfo.processInfo.environment.merging(["GIT_CONFIG_GLOBAL": "/dev/null"]) { $1 }, timeout: 30
        )
        try #require(result.status == 0, "\(String(decoding: result.error, as: UTF8.self))")
        return String(decoding: result.output, as: UTF8.self)
    }

    private func addWithRepository() throws -> TaskItem {
        try git("init", "-q", repository)
        try git("-C", repository, "commit", "-q", "--allow-empty", "-m", "a")
        return try tasks.add(title: "実装する", repository: "~/repo")
    }

    @Test func makesAWorktreeOnlyFromApprovedRepositories() throws {
        let item = try addWithRepository()
        let error = #expect(throws: ToddError.self) { try workspaces.prepare(item) }
        #expect(error?.code == .confirmationRequired)
        #expect(try workspaces.all().isEmpty)

        try RepositoryApprovals(paths: tasks.paths).approve("~/repo", at: repository)
        let workspace = try workspaces.prepare(item)
        #expect(workspace.repository == RepositoryApprovals.canonical(repository))
        #expect(try git("-C", workspace.path, "branch", "--show-current") == "todd/\(item.id.suffix(8))\n")
        #expect(try workspaces.prepare(item) == workspace)
        // 記録もworktreeも、Codexのチャットが書き込める場所には置かない。
        for folder in [tasks.paths.localRoot, tasks.paths.dataRoot] { #expect(!workspace.path.hasPrefix(folder.path + "/")) }
        #expect(!FileManager.default.fileExists(atPath: tasks.paths.localRoot.appending(path: "workspaces.json").path))
    }

    @Test func keepsUncommittedChangesAndTheBranch() throws {
        let item = try addWithRepository()
        try RepositoryApprovals(paths: tasks.paths).approve("~/repo", at: repository)
        let path = try workspaces.prepare(item).path
        let file = URL(filePath: path).appending(path: "new.txt")
        try "a".write(to: file, atomically: true, encoding: .utf8)
        let error = #expect(throws: ToddError.self) { try workspaces.requireClean(item.id) }
        #expect(error?.message.contains("未コミットの変更") == true)
        #expect(throws: ToddError.self) { try workspaces.remove(item.id) }
        #expect(FileManager.default.fileExists(atPath: file.path))

        try git("-C", path, "add", ".")
        try git("-C", path, "commit", "-q", "-m", "b")
        try workspaces.requireClean(item.id)
        try workspaces.remove(item.id)
        #expect(try workspaces.all().isEmpty && !FileManager.default.fileExists(atPath: path))
        // 作業を再開すると、残しておいたブランチの続きになる。
        #expect(FileManager.default.fileExists(atPath: URL(filePath: try workspaces.prepare(item).path).appending(path: "new.txt").path))
        // 手作業で消されていても、作り直せる。
        try FileManager.default.removeItem(atPath: path)
        #expect(FileManager.default.fileExists(atPath: URL(filePath: try workspaces.prepare(item).path).appending(path: "new.txt").path))
    }

    @Test func doesNotWorkOutsideTheDataFolder() throws {
        let item = try tasks.add(title: "調べる"), folder = tasks.paths.workFolder(item.id)
        #expect(try workspaces.prepare(item).path == folder.path)
        try workspaces.remove(item.id)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root)
        #expect(throws: ToddError.self) { try workspaces.prepare(item) }
    }

    private func agent(_ tab: ChatTab, _ state: String?, live: Bool = true) throws -> RunningAgent {
        let state = state.map { #","state":"\#($0)""# } ?? ""
        let json = #"{"id":"t1","tab":"\#(tab.id)","isLive":\#(live),"attach":["/bin/cat"]\#(state)}"#
        return RunningAgent(try JSONDecoder().decode(TerminalPlugin.Terminal.self, from: Data(json.utf8)), tab: try #require(try chats.tab(tab.id)))
    }

    @Test func changesTheWaitingStateOnlyWhenTheVerdictChanges() throws {
        let item = try tasks.add(title: "a"), tab = try chats.startWork(item.id, agent: .claude)
        func expect(_ state: String?, live: Bool = true, _ waiting: WaitingState?, _ line: Int = #line) throws {
            try runtime.updateWaiting([tab.id: agent(tab, state, live: live)])
            #expect(try tasks.snapshot()[item.id]?.waiting == waiting, "\(line)行目")
        }
        try expect(nil, nil)
        try expect("idle", nil)
        try expect("blocked", .owner)
        try expect("working", .ai)
        try expect("done", .owner)
        // オーナーが直した値は、判定が変わるまで保つ。
        try tasks.setWaiting(item.id, .others)
        try expect("done", .others)
        try expect("working", .ai)
        try expect(nil, live: false, .owner)

        try tasks.complete(item.id)
        try expect("working", nil)
        try tasks.reopen(item.id)
        try expect("working", .ai)
    }

    @Test func groupsTerminalsForOtherApps() throws {
        let item = try tasks.add(title: "調べる"), snapshot = try tasks.snapshot()
        let work = ChatRuntime.place(try chats.startWork(item.id, agent: .claude), snapshot)
        let chat = ChatRuntime.place(try chats.open(agent: .claude), snapshot)
        #expect(work.group == .init(id: "todd-\(item.id)", name: "調べる") && work.title == "作業")
        #expect(chat.group == .init(id: "todd", name: "TODD") && chat.title == "Claude Code")
    }

    /// 状態を伝えないプラグインやAIでは、hookの記録から判断する。
    @Test func readsTheStateFromHooks() throws {
        let tab = try chats.startWork("task", agent: .codex)
        func send(_ name: String) throws {
            try chats.handle(JSONDecoder().decode(ChatEvent.self, from: Data(#"{"hook_event_name":"\#(name)"}"#.utf8)), tab: tab.id)
        }
        #expect(try agent(tab, nil).state == nil)
        try send("UserPromptSubmit")
        #expect(try agent(tab, nil).state == .working)
        try send("PermissionRequest")
        #expect(try agent(tab, nil).state == .blocked)
        try send("Stop")
        #expect(try agent(tab, nil).state == .done)
    }

    @Test func choosesTheModelForEachTask() throws {
        func arguments(_ tab: ChatTab, _ workspace: Workspace? = nil) -> [String] {
            AgentCommand(tab, cli: "todd", paths: tasks.paths, workspace: workspace).arguments
        }
        var tab = try chats.startWork("task", agent: .claude, model: "opus", effort: "high")
        #expect(arguments(tab)[0...3] == ["--model", "opus", "--effort", "high"])
        #expect(throws: ToddError.self) { try chats.startWork("b", agent: .claude, model: "--x") }
        #expect(throws: ToddError.self) { try chats.startWork("b", agent: .claude, effort: "none") }
        tab.model = "--dangerously-skip-permissions"
        #expect(arguments(tab)[0...3] == ["--model", "sonnet", "--effort", "low"])

        // リポジトリの設定は使い、同期フォルダに置かれた設定は使わない。
        #expect(arguments(tab).contains("--setting-sources"))
        #expect(!arguments(tab, Workspace(path: "/w", repository: "/r")).contains("--setting-sources"))
        func denies(_ tab: ChatTab) -> Bool { arguments(tab)[5].contains(#""Edit""#) }
        #expect(!denies(tab))
        #expect(denies(try chats.open(agent: .claude)))
        #expect(!arguments(tab)[5].contains("Bash(todd:*)") && arguments(tab)[5].contains("Bash(todd task section task:*)"))

        let codex = try chats.startWork("c", agent: .codex, model: "gpt-5", effort: "high")
        #expect(arguments(codex).starts(with: ["--no-daemon"]) && !arguments(codex).contains("--add-dir"))
        #expect(arguments(codex).contains(#"model_reasoning_effort="high""#))
        // 同じタスクの作業は1つにする。
        #expect(try chats.startWork("task", agent: .claude).id == tab.id)
    }
}
