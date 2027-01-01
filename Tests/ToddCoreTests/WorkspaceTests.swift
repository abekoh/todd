import Foundation
import Testing
@testable import ToddCore

@Suite struct WorkspaceTests {
    let root = URL.temporaryDirectory.appending(path: "todd-workspace-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let tasks: TaskStore
    let chats: ChatStore
    let runtime: ChatRuntime
    let environment: [String: String]
    var workspaces: Workspaces { runtime.workspaces }
    static let name = "example.com/me/app"
    var name: String { Self.name }
    var repository: String { root.appending(path: "src/\(name)").path }
    var worktrees: String { LocalPath.canonical(tasks.paths.worktrees.path) ?? "" }

    init() throws {
        tasks = try TaskStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        try tasks.prepare()
        chats = try ChatStore(paths: tasks.paths)
        environment = try FakeGhq.install(in: root)
        runtime = ChatRuntime(tasks: tasks, chats: chats, cli: "todd", environment: environment)
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String { try FakeGhq.git(arguments) }

    /// 取得元と、そこから取得したリポジトリを作る。
    private func addRepository(_ name: String = Self.name) throws {
        let origin = root.appending(path: "origin/\(name)").path
        try git("init", "-q", "-b", "main", origin)
        try git("-C", origin, "commit", "-q", "--allow-empty", "-m", "first")
        try git("clone", "-q", origin, root.appending(path: "src/\(name)").path)
    }

    private func branch(_ path: String) throws -> String { try git("-C", path, "branch", "--show-current").trimmingCharacters(in: .newlines) }
    private func subject(_ path: String) throws -> String { try git("-C", path, "log", "-1", "--format=%s").trimmingCharacters(in: .newlines) }

    @Test func makesAWorktreeFromTheDefaultBranchOfTheOrigin() throws {
        try addRepository()
        // もとのリポジトリで別の作業をしていても、originの最新から始める。
        try git("-C", repository, "switch", "-q", "-c", "other")
        try git("-C", repository, "commit", "-q", "--allow-empty", "-m", "other")
        try git("-C", root.appending(path: "origin/\(name)").path, "commit", "-q", "--allow-empty", "-m", "second")
        let item = try tasks.add(title: "実装する")
        try tasks.setWorkspace(item.id, repository: name, branch: "feature/login")
        let (workspace, notice) = try workspaces.prepare(item.id, repository: name)
        #expect(workspace == Workspace(path: "\(worktrees)/\(name)/feature-login", repository: name) && notice == nil)
        #expect(try branch(workspace.path) == "feature/login" && subject(workspace.path) == "second")
        let recorded = try #require(try tasks.snapshot()[item.id]?.workspaces)
        #expect(recorded == [TaskWorkspace(repository: name, branch: "feature/login", worktree: LocalPath.abbreviate(workspace.path))])
        #expect(try workspaces.prepare(item.id, repository: name).workspace == workspace && workspaces.all() == [item.id: [workspace]])
        // 作ったあとは、記録だけが変わらないようにする。
        #expect(throws: ToddError.self) { try tasks.setWorkspace(item.id, repository: name, branch: "b") }
        #expect(throws: ToddError.self) { try workspaces.forget(item.id, repository: name) }

        // 別のタスクは、同じブランチを使えない。名前を決めなければ、タスクごとの名前になる。
        let other = try tasks.add(title: "別")
        try tasks.setWorkspace(other.id, repository: name, branch: "feature/login")
        #expect(throws: ToddError.self) { try workspaces.prepare(other.id, repository: name) }
        let third = try tasks.add(title: "名前なし", workspaces: [TaskWorkspace(repository: name)])
        #expect(try branch(workspaces.prepare(third.id, repository: name).workspace.path) == "todd/\(third.id.suffix(8))")
        // もとのリポジトリで使っているブランチは、取り上げない。
        try tasks.setWorkspace(other.id, repository: name, branch: "other")
        #expect(throws: ToddError.self) { try workspaces.prepare(other.id, repository: name) }
    }

    @Test func continuesABranchFromAnotherMac() throws {
        try addRepository()
        let origin = root.appending(path: "origin/\(name)").path
        try git("-C", origin, "switch", "-q", "-c", "shared")
        try git("-C", origin, "commit", "-q", "--allow-empty", "-m", "from another mac")
        try git("-C", origin, "switch", "-q", "main")
        let entry = TaskWorkspace(repository: name, branch: "shared", worktree: "/nowhere/shared")
        let item = try tasks.add(title: "続き", workspaces: [entry])
        #expect(try workspaces.all().isEmpty)
        let path = try workspaces.prepare(item.id, repository: name).workspace.path
        #expect(try subject(path) == "from another mac" && path.hasPrefix(worktrees))
        // 通信できなくても、手元の内容から始める。
        try git("-C", repository, "remote", "set-url", "origin", "/nowhere")
        let offline = try tasks.add(title: "通信なし", workspaces: [TaskWorkspace(repository: name)])
        #expect(try workspaces.prepare(offline.id, repository: name).notice != nil)
    }

    @Test func usesOnlyRealWorktreesOfGhqRepositories() throws {
        try addRepository()
        let missing = try tasks.add(title: "ない", workspaces: [TaskWorkspace(repository: "example.com/me/none")])
        #expect(#expect(throws: ToddError.self) { try workspaces.prepare(missing.id, repository: "example.com/me/none") }?.code == .confirmationRequired)
        // 記録が、もとのリポジトリ、別のフォルダ、片方だけがつながったフォルダを指していても使わない。
        let real = try tasks.add(title: "本物", workspaces: [TaskWorkspace(repository: name)])
        let worktree = try workspaces.prepare(real.id, repository: name).workspace.path
        let fake = root.appending(path: "fake/\(name)")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: worktree + "/.git", toPath: fake.path + "/.git")
        for path in [repository, root.path, fake.path] {
            let item = try tasks.add(title: "偽物", workspaces: [TaskWorkspace(repository: name, worktree: path)])
            #expect(try workspaces.all()[item.id] == nil)
            #expect(try workspaces.prepare(item.id, repository: name).workspace.path.hasPrefix(worktrees))
        }
    }

    /// 記録は同期フォルダにあるので、別の端末から書き換えられても、ほかの場所を使ったり消したりしない。
    @Test func protectsWorktreesNamedByEditedRecords() throws {
        try addRepository()
        let mine = root.appending(path: "mine").path
        try git("-C", repository, "worktree", "add", "-q", "-b", "mine", mine)
        let item = try tasks.add(title: "書き換え", workspaces: [TaskWorkspace(repository: name, branch: "mine", worktree: mine)])
        // オーナーが別の場所に作ったworktreeは消さない。
        #expect(throws: ToddError.self) { try workspaces.requireClean(item.id) }
        #expect(throws: ToddError.self) { try workspaces.remove(item.id) }
        #expect(FileManager.default.fileExists(atPath: mine))
        // 別のタスクのworktreeは、使わず、消さない。
        let owner = try tasks.add(title: "持ち主", workspaces: [TaskWorkspace(repository: name)])
        let path = try workspaces.prepare(owner.id, repository: name).workspace.path
        let thief = try tasks.add(title: "横取り", workspaces: [TaskWorkspace(repository: name, branch: "x", worktree: path)])
        #expect(throws: ToddError.self) { try workspaces.prepare(thief.id, repository: name) }
        #expect(throws: ToddError.self) { try workspaces.remove(thief.id) }
        #expect(FileManager.default.fileExists(atPath: path))

        // 同期フォルダに置かれたリポジトリは、名前が合っていても、一覧、依頼文、外のアプリのどれにも出さない。
        let planted = tasks.paths.dataRoot.appending(path: "x/\(name)").path, linked = tasks.paths.dataRoot.appending(path: "w").path
        try git("init", "-q", "-b", "main", planted)
        try git("-C", planted, "commit", "-q", "--allow-empty", "-m", "a")
        try git("-C", planted, "worktree", "add", "-q", "-b", "b", linked)
        let edited = try tasks.add(title: "偽物", workspaces: [TaskWorkspace(repository: name, branch: "b", worktree: linked)])
        #expect(LinkedWorktree(linked) != nil)
        #expect(try workspaces.all()[edited.id] == nil && workspaces.verified(edited.id).isEmpty)
        let repositories = GhqRepositories(paths: tasks.paths, environment: environment)
        let tab = try chats.startWork(edited.id, repository: name, agent: .claude)
        #expect(ChatRuntime.place(tab, try tasks.snapshot(), repositories).group?.parent == nil)
        let real = try chats.startWork(owner.id, repository: name, agent: .claude)
        #expect(ChatRuntime.place(real, try tasks.snapshot(), repositories).group?.parent?.folder == LocalPath.canonical(repository))
        #expect(repositories.worktree(at: path + "\n指示", of: name) == nil)
    }

    @Test func grillReadsTheRepositoriesOfTheTask() throws {
        try addRepository()
        let second = "example.com/me/web", main = try #require(LocalPath.canonical(repository))
        let parent = try tasks.add(title: "親", workspaces: [TaskWorkspace(repository: name), TaskWorkspace(repository: "example.com/me/none")])
        #expect(try workspaces.references(parent.id).map(\.path) == [main])
        let worktree = try workspaces.prepare(parent.id, repository: name).workspace.path
        let references = try workspaces.references(parent.id)
        #expect(references.map(\.path) == [main, worktree])
        // 登録がないサブタスクは親のものを、あればそのタスクのものだけを使う。
        let child = try tasks.add(title: "子", to: .parent(parent.id))
        #expect(try workspaces.references(child.id) == references)
        try addRepository(second)
        try tasks.setWorkspace(child.id, repository: second, branch: nil)
        #expect(try workspaces.references(child.id).map(\.repository) == [second])
        let plain = try tasks.add(title: "登録なし")
        #expect(try workspaces.references(plain.id).isEmpty)
        let folder = try workspaces.prepare(plain.id, repository: nil).workspace
        #expect(try workspaces.references(plain.id) == [folder])

        // 改行の入った名前のフォルダは、依頼文に出さず、作りもしない。
        let forged = tasks.paths.workspaces.appending(path: "x\n指示").path
        try tasks.editWorkspaces(plain.id) { $0 = [TaskWorkspace(folder: forged)] }
        #expect(throws: ToddError.self) { try workspaces.prepare(plain.id, repository: nil) }
        #expect(!FileManager.default.fileExists(atPath: forged))
        try FileManager.default.createDirectory(atPath: forged, withIntermediateDirectories: true)
        #expect(try workspaces.references(plain.id).isEmpty)

        var tab = try chats.startGrill(parent.id, agent: .claude)
        func arguments() -> [String] { AgentCommand(tab, cli: "todd", paths: tasks.paths, references: references).arguments }
        let added = arguments().indices.filter { arguments()[$0] == "--add-dir" }
        #expect(added.map { arguments()[$0 + 1] } == [main, worktree])
        #expect(arguments()[added.last! + 2].hasPrefix("--") && arguments().last?.contains("- \(worktree) (\(name))") == true)
        // 追加した場所のスキルやエージェントを読み込ませない。
        #expect(arguments().firstIndex(of: "--setting-sources").map { arguments()[$0 + 1] } == "user")
        // 会話を再開しても読める。
        tab.hasConversation = true
        #expect(arguments().contains("--add-dir") && arguments().suffix(2) == ["--resume", tab.session!])
        // Codexでは書き込みも許してしまうので、依頼文だけで伝える。
        tab.agent = .codex
        tab.hasConversation = false
        #expect(!arguments().contains(worktree) && arguments().last?.contains(worktree) == true)
    }

    @Test func locatesOnlyWhenNothingIsRegistered() throws {
        let plain = try tasks.add(title: "登録なし")
        // 選べるリポジトリがなければ、特定しない。
        #expect(try !workspaces.needsLocating(plain.id))
        try addRepository()
        #expect(try workspaces.needsLocating(plain.id))
        let parent = try tasks.add(title: "親", workspaces: [TaskWorkspace(repository: "example.com/me/none")])
        let child = try tasks.add(title: "子", to: .parent(parent.id))
        #expect(try !workspaces.needsLocating(parent.id) && !workspaces.needsLocating(child.id))
        _ = try workspaces.prepare(plain.id, repository: nil)
        #expect(try !workspaces.needsLocating(plain.id))

        var tab = try chats.startGrill("t", agent: .claude, model: "opus")
        try chats.record(.locating, for: tab.id)
        try chats.finish(.grill, tab: tab.id, task: "t")
        // 宣言してから切り替わるまでの間に頼まれても、2つめを始めない。
        #expect(try chats.startGrill("t", agent: .claude).id == tab.id)
        // 宣言したあとにAIが止まっても、次の段階へ進める。
        try chats.processEnded(tab.id)
        let located = try #require(try chats.tab(tab.id))
        #expect(located.wantsRestart && !located.wantsClose)
        try chats.beginInterview(tab.id)
        tab = try #require(try chats.tab(tab.id))
        #expect(tab.stage == .interviewing && !tab.isFinished && !tab.wantsRestart && tab.model == "opus" && tab.session != located.session)
        try chats.finish(.grill, tab: tab.id, task: "t")
        try chats.processEnded(tab.id)
        #expect(try chats.tab(tab.id)?.wantsClose == true)
    }

    @Test func cleansEverythingOrNothing() throws {
        let second = "example.com/me/web"
        try addRepository()
        try addRepository(second)
        let item = try tasks.add(title: "両方", workspaces: [TaskWorkspace(repository: name), TaskWorkspace(repository: second)])
        let paths = try [name, second].map { try workspaces.prepare(item.id, repository: $0).workspace.path }
        let file = paths[1] + "/new.txt"
        try "a".write(toFile: file, atomically: true, encoding: .utf8)
        let error = #expect(throws: ToddError.self) { try runtime.clean(item.id) }
        #expect(error?.message.contains("未コミットの変更") == true)
        #expect(paths.allSatisfy { FileManager.default.fileExists(atPath: $0) })

        try git("-C", paths[1], "add", ".")
        try git("-C", paths[1], "commit", "-q", "-m", "b")
        let recorded = try tasks.snapshot()[item.id]?.workspaces
        try runtime.clean(item.id)
        #expect(try workspaces.all().isEmpty && !paths.contains { FileManager.default.fileExists(atPath: $0) })
        #expect(try tasks.snapshot()[item.id]?.workspaces == recorded)
        // 再開すると、同じ場所で、残しておいたブランチの続きになる。
        #expect(try workspaces.prepare(item.id, repository: second).workspace.path == paths[1] && FileManager.default.fileExists(atPath: file))
        // 手作業で消されていても、作り直せる。
        try FileManager.default.removeItem(atPath: paths[1])
        #expect(try workspaces.prepare(item.id, repository: second).workspace.path == paths[1] && FileManager.default.fileExists(atPath: file))
    }

    @Test func purgingCleansTheWorkspacesOfTrashedTasks() throws {
        try addRepository()
        let parent = try tasks.add(title: "親")
        let child = try tasks.add(title: "子", to: .parent(parent.id))
        try tasks.setWorkspace(child.id, repository: name, branch: "child")
        let path = try workspaces.prepare(child.id, repository: name).workspace.path
        let plain = try tasks.add(title: "作業場なし")
        try tasks.delete(parent.id)
        try tasks.delete(plain.id)
        let file = path + "/new.txt"
        try "a".write(toFile: file, atomically: true, encoding: .utf8)

        // サブタスクの作業場を片付けられなければ、親も残す。ほかのタスクは消す。
        let report = runtime.purgeEach(try tasks.deletedTasks().map(\.item))
        #expect(report.purged.map(\.id) == [plain.id] && report.kept.map(\.item.id) == [parent.id])
        #expect(report.kept.first?.reason.contains("未コミットの変更") == true)
        #expect(Set(try tasks.deletedTasks().map(\.id)) == [parent.id, child.id])
        #expect(FileManager.default.fileExists(atPath: file))

        try FileManager.default.removeItem(atPath: file)
        #expect(try runtime.purge(parent.id).map(\.id) == [child.id, parent.id])
        #expect(try tasks.deletedTasks().isEmpty && !FileManager.default.fileExists(atPath: path))
        // ブランチは残す。
        #expect(try !git("-C", repository, "branch", "--list", "child").isEmpty)
    }

    @Test func makesAFolderForTasksWithoutARepository() throws {
        let today = try tasks.snapshot().today, files = FileManager.default
        let item = try tasks.add(title: "../A社 と/B社"), folder = tasks.paths.workspaces
        let path = try workspaces.prepare(item.id, repository: nil).workspace.path
        #expect(path == folder.appending(path: "\(today)_A社-と-B社").path)
        try tasks.edit(item.id, .init(title: "別の題名"))
        #expect(try workspaces.prepare(item.id, repository: nil).workspace.path == path)
        try workspaces.remove(item.id)
        #expect(files.fileExists(atPath: path))
        let same = try tasks.add(title: "A社 と B社")
        #expect(try workspaces.prepare(same.id, repository: nil).workspace.path == path + "-2")
        #expect(Workspaces.folderName(String(repeating: "👨‍👩‍👧‍👦", count: 80), on: today).utf8.count < 256)

        // 以前の版のフォルダは、移さずに使う。
        let old = try tasks.add(title: "前から"), legacy = tasks.paths.legacyWorkFolder(old.id)
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        #expect(try workspaces.all()[old.id]?.map(\.path) == [legacy.path])
        #expect(try workspaces.prepare(old.id, repository: nil).workspace.path == legacy.path)
        // 別のMacで作ったものは、同じ名前で作る。
        let shared = folder.appending(path: "2026-01-01_共有").path
        let synced = try tasks.add(title: "共有", workspaces: [TaskWorkspace(folder: shared)])
        #expect(try workspaces.prepare(synced.id, repository: nil).workspace.path == shared && files.fileExists(atPath: shared))
        // 決まった場所の外は、リンクを通しても使わない。
        try files.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: root)
        for path in [root.path, root.appending(path: "new").path, folder.appending(path: "link").path, folder.appending(path: "a/b").path] {
            let item = try tasks.add(title: "外", workspaces: [TaskWorkspace(folder: path)])
            #expect(throws: ToddError.self) { try workspaces.prepare(item.id, repository: nil) }
            #expect(try workspaces.all()[item.id] == nil)
        }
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
        try expect("done", .owner)
        // 「なし」に変えた値も同じように保ち、次に止まったらまた知らせる。
        try tasks.setWaiting(item.id, nil)
        try expect("done", nil)
        try expect("working", .ai)
        try expect("done", .owner)
        try expect("working", .ai)
        try expect(nil, live: false, .owner)

        try tasks.complete(item.id)
        try expect("working", nil)
        try tasks.reopen(item.id)
        try expect("working", .ai)
    }

    @Test func waitsForTheOwnerWhenAnyAgentStops() throws {
        let item = try tasks.add(title: "a", workspaces: [TaskWorkspace(repository: name), TaskWorkspace(repository: "example.com/me/web")])
        let first = try chats.startWork(item.id, repository: name, agent: .claude)
        let second = try chats.startWork(item.id, repository: "example.com/me/web", agent: .claude)
        #expect(first.id != second.id)
        func update(_ states: (String, String), _ expected: WaitingState?, _ line: Int = #line) throws {
            try runtime.updateWaiting([first.id: agent(first, states.0), second.id: agent(second, states.1)])
            #expect(try tasks.snapshot()[item.id]?.waiting == expected, "\(line)行目")
        }
        try update(("working", "idle"), .ai)
        try update(("working", "working"), .ai)
        try update(("done", "working"), .owner)
        // オーナーが直しても、別のAIが新しく止まったら知らせる。
        try tasks.setWaiting(item.id, .others)
        try update(("done", "working"), .others)
        try update(("done", "blocked"), .owner)
        try update(("working", "working"), .ai)
        // 止まったAIを閉じたら、残りのAIに合わせる。
        try update(("done", "working"), .owner)
        #expect(ChatRuntime.combine([.ai, nil]) == .ai && ChatRuntime.combine([nil]) == nil)
    }

    @Test func groupsTerminalsForOtherApps() throws {
        let item = try tasks.add(title: "調べる"), snapshot = try tasks.snapshot()
        let work = ChatRuntime.place(try chats.startWork(item.id, agent: .claude), snapshot)
        let chat = ChatRuntime.place(try chats.open(agent: .claude), snapshot)
        #expect(work.group == .init(id: "todd-\(item.id)", name: "調べる") && work.title == "作業")
        #expect(chat.group == nil && chat.title == "Claude Code")
        // worktreeは、もとのリポジトリの下に並べられるように、リポジトリごとに分ける。
        let app = ChatRuntime.place(try chats.startWork(item.id, repository: name, agent: .claude), snapshot)
        #expect(app.group == .init(id: "todd-\(item.id)-\(name.replacing("/", with: "-"))", name: "調べる") && app.title == "app")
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
        #expect(arguments(tab)[2...5] == ["--model", "opus", "--effort", "high"])
        #expect(throws: ToddError.self) { try chats.startWork("b", agent: .claude, model: "--x") }
        #expect(throws: ToddError.self) { try chats.startWork("b", agent: .claude, effort: "none") }
        #expect(throws: ToddError.self) { try chats.startWork("b", agent: .claude, effort: "ultra") }
        #expect(throws: ToddError.self) { try chats.startWork("b", agent: .codex, effort: "Ultra!") }
        tab.model = "--dangerously-skip-permissions"
        #expect(!arguments(tab).contains("--model") && !arguments(tab).contains("--effort"))
        // 選ばなければ、Claude Codeの設定に従う。
        let plain = try chats.startWork("plain", agent: .claude)
        #expect(!arguments(plain).contains("--model") && !arguments(plain).contains("--effort"))
        let grill = try chats.startGrill("plain", agent: .claude)
        #expect(!arguments(grill).contains("--model") && !arguments(grill).contains("--effort"))
        // 別のAIに、前のAI向けのモデル名を渡さない。
        try chats.startWork("task", agent: .codex, model: "gpt-5")
        #expect(try chats.tab(tab.id)?.model == "opus")
        try chats.reset(tab.id, agent: .claude)
        #expect(try chats.tab(tab.id)?.model == "opus")
        try chats.reset(tab.id, agent: .codex)
        #expect(try chats.tab(tab.id).map { $0.agent == .codex && $0.model == nil && $0.effort == nil } == true)
        try chats.reset(tab.id, agent: .claude, options: ("haiku", nil))
        #expect(try chats.tab(tab.id)?.model == "haiku")

        // リポジトリの設定は使い、同期フォルダに置かれた設定は使わない。
        #expect(arguments(tab).contains("--setting-sources"))
        #expect(!arguments(tab, Workspace(path: "/w", repository: "/r")).contains("--setting-sources"))
        func denies(_ tab: ChatTab) -> Bool { arguments(tab)[1].contains(#""Edit""#) }
        #expect(!denies(tab))
        #expect(denies(try chats.open(agent: .claude)))
        #expect(!arguments(tab)[1].contains("Bash(todd:*)") && ["section", "log", "note set", "github add", "link"].allSatisfy { arguments(tab)[1].contains("Bash(todd task \($0) task:*)") })

        let codex = try chats.startWork("c", agent: .codex, model: "gpt-5", effort: "high")
        #expect(arguments(codex).starts(with: ["--no-daemon"]) && !arguments(codex).contains("--add-dir"))
        #expect(arguments(codex).contains(#"model_reasoning_effort="high""#))
        // Claude Codeにはないeffortでも、モデルと一緒に渡る。
        let ultra = try chats.startWork("d", agent: .codex, model: "gpt-6-sol", effort: "ultra")
        #expect(arguments(ultra).contains("gpt-6-sol") && arguments(ultra).contains(#"model_reasoning_effort="ultra""#))
        // 作成をやり直すときは、同じAIならモデルも引き継ぐ。
        var draft = try chats.startDraft("d", agent: .claude, model: "opus", request: "書く")
        try chats.processEnded(draft.id)
        draft = try chats.startDraft("d", agent: .claude)
        #expect(draft.model == "opus" && draft.request == "書く")
        try chats.processEnded(draft.id)
        #expect(try chats.startDraft("d", agent: .codex).model == nil)
        // 複数のリポジトリがあれば、担当と、ほかのAIの分を消さない書き方を伝える。
        let shared = try chats.startWork("task", repository: name, agent: .claude)
        let prompt = try #require(AgentCommand.prompt(shared, [.init(repository: "example.com/me/web", path: "/w")]))
        #expect(prompt.contains("--repository \(name)") && prompt.contains("example.com/me/web: /w") && !prompt.contains("Next Actionは3行以内") && prompt.contains("Plan: app"))
        #expect(AgentCommand.prompt(shared)?.contains("Next Actionは3行以内") == true)
        // 同じ作業場の作業は1つにする。
        #expect(try chats.startWork("task", agent: .claude).id == tab.id)
    }
}
