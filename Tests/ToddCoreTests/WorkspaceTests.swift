import Foundation
import GRDB
import Testing
@testable import ToddCore

/// 応答をファイルで差し替えられる `herdr`。呼び出しを1行ずつ記録する。
struct FakeHerdr {
    let root = URL.temporaryDirectory.appending(path: "todd-herdr-\(UUIDv7.generate())", directoryHint: .isDirectory)
    var environment: [String: String] { ["PATH": "\(root.appending(path: "bin").path):/usr/bin:/bin"] }

    init() throws {
        let bin = root.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let herdr = bin.appending(path: "herdr")
        try """
            #!/bin/sh
            echo "$*" >> '\(root.path)/log'
            file='\(root.path)/'"$1-$2"
            if [ -f "$file.fail" ]; then cat "$file.fail" >&2; exit 1; fi
            if [ "$1 $2" = "agent start" ] && [ -f '\(root.path)/started' ]; then cp '\(root.path)/started' '\(root.path)/agent-list'; fi
            if [ -f "$file" ]; then cat "$file"; else echo '{"result":{"agents":[],"workspaces":[],"panes":[]}}'; fi
            """.write(to: herdr, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: herdr.path)
    }

    func respond(_ command: String, _ result: String) throws { try write(command, #"{"result":\#(result)}"#) }
    func fail(_ command: String, _ code: String) throws { try write(command + ".fail", #"{"error":{"code":"\#(code)","message":"m"}}"#) }
    func write(_ name: String, _ text: String) throws {
        try text.write(to: root.appending(path: name), atomically: true, encoding: .utf8)
    }
    static func agents(_ states: [(String, String, Int?)]) -> String {
        #"{"agents":["# + states.map {
            #"{"workspace_id":"\#($0.0)","agent_status":"\#($0.1)","completion_seq":\#($0.2.map(String.init) ?? "null")}"#
        }.joined(separator: ",") + "]}"
    }
    func setAgents(_ states: (String, String, Int?)...) throws { try respond("agent-list", Self.agents(states)) }
    func calls(_ prefix: String) -> [String] {
        ((try? String(contentsOf: root.appending(path: "log"), encoding: .utf8)) ?? "").split(separator: "\n")
            .map(String.init).filter { $0.hasPrefix(prefix) }
    }
}

@Suite struct WorkspaceTests {
    let herdr: FakeHerdr
    let tasks: TaskStore
    let store: WorkspaceStore
    let checkout: URL

    init() throws {
        herdr = try FakeHerdr()
        tasks = try TaskStore(paths: ToddPaths(dataRoot: herdr.root.appending(path: "data"), localRoot: herdr.root.appending(path: "local")))
        store = try WorkspaceStore(tasks: tasks, startupLimit: 0.5)
        checkout = herdr.root.appending(path: "checkout", directoryHint: .isDirectory)
        try addWorktree(of: "repo", at: checkout)
    }

    /// 本物のGitで、リポジトリとworktreeを作る。
    private func addWorktree(of name: String, at path: URL) throws {
        let repository = herdr.root.appending(path: name).path
        for arguments in [
            ["init", "-q", repository],
            ["-C", repository, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "a"],
            ["-C", repository, "worktree", "add", "-q", path.path],
        ] {
            let git = Process()
            git.executableURL = URL(filePath: "/usr/bin/git")
            git.arguments = arguments
            git.environment = ProcessInfo.processInfo.environment.merging(["GIT_CONFIG_GLOBAL": "/dev/null"]) { $1 }
            try git.run()
            git.waitUntilExit()
            try #require(git.terminationStatus == 0)
        }
    }

    /// Codexのチャットのように、記録を直接書き換える。
    private func tamper(_ item: TaskItem, _ column: String, _ value: String) throws {
        try StateDatabase.open(tasks.paths.state).write {
            try $0.execute(sql: "UPDATE workspaces SET \(column) = ? WHERE task = ?", arguments: [value, item.id])
        }
    }

    private func respondWithWorktree() throws {
        let opened = #"{"workspace":{"workspace_id":"w1"},"worktree":{"path":"\#(checkout.path)"}}"#
        try herdr.respond("worktree-create", opened)
        try herdr.respond("worktree-open", opened.replacing("w1", with: "w7"))
        try herdr.respond("workspace-list", #"{"workspaces":[{"workspace_id":"w1","worktree":{"checkout_path":"\#(checkout.path)"}}]}"#)
        try herdr.respond("pane-list", #"{"panes":[{"pane_id":"w0:p1","workspace_id":"w0"},{"pane_id":"w1:p1","workspace_id":"w1"},{"pane_id":"w7:p1","workspace_id":"w7"}]}"#)
        try herdr.write("started", #"{"result":\#(FakeHerdr.agents([("w1", "working", nil)]))}"#)
    }

    /// リポジトリのある作業場を始める。
    private func startWithRepository() throws -> TaskItem {
        let item = try tasks.add(title: "実装する", repository: "~/repo")
        try RepositoryApprovals(paths: tasks.paths).approve("~/repo", at: herdr.root.appending(path: "repo").path)
        try respondWithWorktree()
        try store.start(item.id, agent: .claude, cli: "/App s/todd", environment: herdr.environment)
        return item
    }

    private func waiting(_ item: TaskItem) throws -> WaitingState? { try tasks.snapshot()[item.id]?.waiting }

    @Test func startsAnAgentInAWorktree() throws {
        let item = try startWithRepository()
        #expect(herdr.calls("worktree create").first?.contains("--branch todd/\(item.id.suffix(8)) --label 実装する --no-focus") == true)
        let launch = try #require(herdr.calls("agent start").first)
        #expect(launch.contains("--kind claude --pane w1:p1") && launch.hasSuffix("Read .todd/request.md and follow it."))
        #expect(!launch.contains("--setting-sources"))

        let request = try String(contentsOf: checkout.appending(path: ".todd/request.md"), encoding: .utf8)
        #expect(request.contains("'/App s/todd' task show \(item.id) --json"))
        #expect(try String(contentsOf: checkout.appending(path: ".todd/.gitignore"), encoding: .utf8) == "*\n")
        let settings = try String(contentsOf: tasks.paths.workspaceSettings(item.id), encoding: .utf8)
        #expect(settings.contains("Bash('/App s/todd' workspace report \(item.id):*)") && !settings.contains("todd':*"))
        #expect(!tasks.paths.workspaceSettings(item.id).path.hasPrefix(tasks.paths.localRoot.path + "/"))
        #expect(try waiting(item) == .ai)
        // 動いている間は、二重に起動しない。
        #expect(throws: ToddError.self) { try store.start(item.id, agent: .claude, cli: "todd", environment: herdr.environment) }
        #expect(herdr.calls("worktree create").count == 1 && herdr.calls("agent start").count == 1)
    }

    @Test func treatsPromptsAndImmediateWorkAsStarted() throws {
        try herdr.fail("agent-start", "agent_not_ready")
        let item = try tasks.add(title: "調べる")
        let folder = tasks.paths.workFolder(item.id).path
        try herdr.respond("workspace-create", #"{"workspace":{"workspace_id":"w2"}}"#)
        try herdr.respond("pane-list", #"{"panes":[{"pane_id":"w2:p1","workspace_id":"w2","cwd":"\#(folder)"}]}"#)
        #expect(throws: ToddError.self) { try store.start(item.id, agent: .claude, cli: "todd", environment: herdr.environment) }
        // 失敗しても作業場の記録は残り、同じ場所でやり直せる。
        #expect(try store.workspace(of: item.id)?.path == folder)
        try herdr.respond("workspace-list", #"{"workspaces":[{"workspace_id":"w2"}]}"#)
        try FileManager.default.removeItem(at: herdr.root.appending(path: "agent-start.fail"))
        try herdr.write("started", #"{"result":\#(FakeHerdr.agents([("w2", "blocked", nil)]))}"#)
        try store.start(item.id, agent: .claude, cli: "todd", environment: herdr.environment)
        #expect(herdr.calls("workspace create").count == 1)
        #expect(herdr.calls("agent start").last?.contains("--setting-sources user") == true)
        #expect(try waiting(item) == .owner)
    }

    @Test func usesOnlyRepositoriesTheOwnerApproved() throws {
        let item = try tasks.add(title: "a", repository: herdr.root.appending(path: "repo").path)
        try respondWithWorktree()
        let error = #expect(throws: ToddError.self) { try store.start(item.id, agent: .claude, cli: "todd", environment: herdr.environment) }
        #expect(error?.code == .confirmationRequired)
        #expect(herdr.calls("worktree").isEmpty)
        #expect(throws: ToddError.self) { try RepositoryApprovals(paths: tasks.paths).approve("x", at: herdr.root.appending(path: "bin").path) }
    }

    @Test func doesNotFollowLinksWhenWritingTheRequest() throws {
        let outside = herdr.root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: checkout.appending(path: ".todd"), withDestinationURL: outside)
        #expect(throws: ToddError.self) { _ = try startWithRepository() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func rejectsTamperedRecords() throws {
        let item = try startWithRepository()
        try herdr.setAgents()
        func expectRejection() throws {
            let before = herdr.calls("")
            #expect(throws: ToddError.self) { try store.start(item.id, agent: .claude, cli: "todd", environment: herdr.environment) }
            #expect(throws: ToddError.self) { try store.open(item.id, environment: herdr.environment) }
            #expect(throws: ToddError.self) { try store.clean(item.id, environment: herdr.environment) }
            #expect(herdr.calls("") == before)
        }
        // 認めていないリポジトリの、本物のworktree
        let evil = herdr.root.appending(path: "evil-checkout")
        try addWorktree(of: "evil", at: evil)
        try tamper(item, "path", evil.path)
        try expectRejection()
        try tamper(item, "repository", herdr.root.appending(path: "evil").path)
        try expectRejection()
        // 認めたリポジトリのworktreeを名乗るだけのフォルダ
        let fake = herdr.root.appending(path: "fake")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: checkout.appending(path: ".git"), to: fake.appending(path: ".git"))
        try tamper(item, "repository", herdr.root.appending(path: "repo").path)
        try tamper(item, "path", fake.path)
        try expectRejection()

        try tamper(item, "path", checkout.path)
        try store.start(item.id, agent: .claude, cli: "todd", environment: herdr.environment)
    }

    @Test func doesNotUseALinkedWorkFolder() throws {
        let item = try tasks.add(title: "調べる")
        let folder = tasks.paths.workFolder(item.id)
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: checkout)
        #expect(throws: ToddError.self) { try store.start(item.id, agent: .claude, cli: "todd", environment: herdr.environment) }
        #expect(herdr.calls("workspace create").isEmpty && herdr.calls("agent start").isEmpty)
    }

    @Test func changesTheWaitingStateOnlyWhenTheVerdictChanges() throws {
        let item = try startWithRepository()
        func refresh() throws { try store.refresh(environment: herdr.environment) }
        try herdr.setAgents(("w1", "done", 3), ("other", "working", nil))
        try refresh()
        #expect(try waiting(item) == .owner)
        // オーナーが直した値は、判定が変わるまで保つ。
        try tasks.setWaiting(item.id, .others)
        try herdr.setAgents(("w1", "idle", 3))
        try refresh()
        #expect(try waiting(item) == .others)
        try herdr.setAgents(("w1", "working", nil))
        try refresh()
        #expect(try waiting(item) == .ai)
        // herdrが止まっている間は変えない。
        try herdr.fail("agent-list", "server_not_running")
        #expect(try !store.refresh(environment: herdr.environment))
        #expect(try waiting(item) == .ai)
        try FileManager.default.removeItem(at: herdr.root.appending(path: "agent-list.fail"))
        try herdr.setAgents()
        try refresh()
        #expect(try waiting(item) == .owner)

        try tasks.complete(item.id)
        try herdr.setAgents(("w1", "working", nil))
        try refresh()
        #expect(try waiting(item) == nil)
        try tasks.reopen(item.id)
        try refresh()
        #expect(try waiting(item) == .ai)
    }

    @Test func judgesFromAllAgents() {
        func verdict(_ statuses: [Herdr.Status], _ hasWorked: Bool = false, _ last: String? = nil) -> WaitingState? {
            WorkspaceStore.verdict(statuses, hasWorked: hasWorked, last: last)
        }
        #expect(verdict([.idle]) == nil && verdict([.unknown], true, "ai") == nil)
        #expect(verdict([.idle], true) == .owner && verdict([.done]) == .owner)
        #expect(verdict([.working, .blocked]) == .owner && verdict([.working, .idle], true) == .ai)
        #expect(verdict([], true, "ai") == .owner && verdict([], true, "owner") == nil)
    }

    @Test func cleansOnlyItsOwnWorkspace() throws {
        let item = try startWithRepository()
        func clean() throws { try store.clean(item.id, environment: herdr.environment) }
        #expect(throws: ToddError.self) { try clean() }
        #expect(herdr.calls("worktree remove").isEmpty)

        try herdr.setAgents(("w1", "done", 3))
        try herdr.fail("worktree-remove", "dirty_worktree_requires_force")
        let error = #expect(throws: ToddError.self) { try clean() }
        #expect(error?.message.contains("未コミットの変更") == true)
        #expect(try store.workspace(of: item.id) != nil)
        try FileManager.default.removeItem(at: herdr.root.appending(path: "worktree-remove.fail"))

        // 同じIDが別の場所を指していたら、それには触れず、自分のworktreeを開き直す。
        try herdr.respond("workspace-list", #"{"workspaces":[{"workspace_id":"w1","worktree":{"checkout_path":"/tmp"}}]}"#)
        try clean()
        #expect(herdr.calls("worktree remove").last == "worktree remove --workspace w7")
        #expect(!herdr.calls("worktree remove").contains { $0.contains("--force") })
        #expect(try store.workspace(of: item.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: tasks.paths.workspaceSettings(item.id).path))
    }

    @Test func findsTheTerminalShowingHerdr() {
        let processes = """
                1     0 /sbin/launchd
              300     1 /opt/homebrew/bin/herdr
              400     1 /Applications/My Term.app/Contents/MacOS/term
              410   400 /usr/bin/login
              420   410 -/bin/zsh
              430   420 herdr
            """
        #expect(TerminalApp.application(in: processes) == "/Applications/My Term.app")
        #expect(TerminalApp.application(in: "300 1 herdr\n1 0 /sbin/launchd") == nil)
    }
}
