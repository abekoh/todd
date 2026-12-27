import Foundation
import GRDB

/// タスクの作業場。herdrのワークスペースとの対応を、作ったMacだけに記録する。
public struct Workspace: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "workspaces"

    public let task: String
    /// herdrでのID
    var workspace: String
    /// worktreeか、タスク用のフォルダ
    public internal(set) var path: String
    /// worktreeのもとのリポジトリ。タスク用のフォルダを使う場合は `nil`。
    public let repository: String?
    /// AIが作業を始めたことがあるか
    var hasWorked = false
    /// 最後の判定。これと違う結果が出たときだけ、待ち状態を書き換える。
    var verdict: String?
}

/// 作業場の作成、表示、片付けと、待ち状態の判定。GUIとCLIの両方が使う。
public final class WorkspaceStore: Sendable {
    private let queue: DatabaseQueue
    private let paths: ToddPaths
    private let tasks: TaskStore
    private let approvals: RepositoryApprovals
    /// AIの起動を待つ時間
    private let startupLimit: TimeInterval

    public init(tasks: TaskStore, startupLimit: TimeInterval = 15) throws {
        self.tasks = tasks
        self.startupLimit = startupLimit
        paths = tasks.paths
        approvals = RepositoryApprovals(paths: tasks.paths)
        queue = try StateDatabase.open(tasks.paths.state)
    }

    public func all() throws -> [Workspace] { try queue.read { try Workspace.fetchAll($0) } }
    public func workspace(of task: String) throws -> Workspace? { try queue.read { try Workspace.fetchOne($0, key: task) } }

    // MARK: 開始

    /// 作業場を作り、AIに依頼する。すでにあれば、その中でAIを起動し直す。
    ///
    /// - Parameter cli: 作業場のAIが、内容を読み、進み具合を書くために使う `todd` の場所
    public func start(_ id: String, agent: ChatAgent, cli: String, environment: [String: String]) throws {
        try exclusively(id) {
            let snapshot = try tasks.snapshot()
            guard let item = snapshot[id] else { throw ToddError(.notFound, "タスクが見つかりません: \(id)") }
            guard !item.isDone else { throw ToddError(.failed, "完了したタスクです: \(item.title)") }
            let herdr = Herdr(environment: environment)
            try translated {
                var record = try workspace(of: id)
                if let current = record, !FileManager.default.fileExists(atPath: current.path) {
                    // worktreeがherdrやGitの操作で消されていたら、作り直す。
                    try forget(current)
                    record = nil
                } else if let current = record, current.repository == nil, (try? verified(current)) == nil {
                    // データの場所を変えた場合など。正しい場所はIDから決まるので、作り直せる。
                    try forget(current)
                    record = nil
                }
                record = try record.map(verified)
                let workspace = try record.map { try reopen($0, item, herdr) } ?? create(item, herdr)
                guard try !herdr.agents().contains(where: { $0.workspaceId == workspace.workspace }) else {
                    throw ToddError(.failed, "この作業場では、すでにAIが動いています")
                }
                try launch(agent, in: workspace, item, cli, herdr)
            }
        }
        // 作業場はできているので、ここで失敗しても次の問い合わせに任せる。
        _ = try? refresh(environment: environment)
    }

    private func create(_ item: TaskItem, _ herdr: Herdr) throws -> Workspace {
        let record: Workspace
        if let repository = item.repository {
            guard let path = try approvals.path(of: repository) else {
                throw ToddError(.confirmationRequired, "このMacで使ってよいか確認していないリポジトリです: \(repository)")
            }
            let opened = try herdr.createWorktree(repository: path, branch: "todd/\(item.id.suffix(8))", label: item.title)
            guard let worktree = opened.worktree else { throw ToddError(.failed, "herdrの応答にworktreeの場所がありません") }
            record = Workspace(task: item.id, workspace: opened.workspace.workspaceId, path: worktree.path, repository: path)
        } else {
            let folder = paths.workFolder(item.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try requireWorkFolder(folder.path, of: item.id)
            let opened = try herdr.createWorkspace(folder: folder.path, label: item.title)
            record = Workspace(task: item.id, workspace: opened.workspace.workspaceId, path: folder.path, repository: nil)
        }
        try save(record)
        return record
    }

    private func launch(_ agent: ChatAgent, in workspace: Workspace, _ item: TaskItem, _ cli: String, _ herdr: Herdr) throws {
        let workspace = try verified(workspace)
        let folder = URL(filePath: workspace.path)
        // 同期フォルダの中なので、別の端末から、起動時に動くコマンドを置かれるおそれがある。
        if workspace.repository == nil, agent == .codex, FileManager.default.fileExists(atPath: folder.appending(path: ".codex").path) {
            throw ToddError(.failed, "作業フォルダに .codex があります。中のコマンドが実行されるおそれがあるため、起動しません")
        }
        try writeRequest(WorkspaceGuide.request(item, cli: cli), in: folder)
        let settings = paths.workspaceSettings(item.id)
        try Files.write(
            Data(WorkspaceGuide.claudeSettings(item.id, cli: cli).utf8), to: settings, temporary: settings.deletingLastPathComponent()
        )
        guard let pane = try herdr.panes().first(where: { $0.workspaceId == workspace.workspace }) else {
            throw ToddError(.failed, "作業場に端末がありません")
        }

        var failure: Herdr.Failure?
        do {
            try herdr.startAgent(
                "todd-\(item.id.suffix(8).lowercased())", kind: agent.rawValue, pane: pane.paneId,
                arguments: WorkspaceGuide.arguments(agent, settings: settings.path, isRepository: workspace.repository != nil)
            )
        } catch let error as Herdr.Failure {
            // 信頼の確認で止まったときと、すぐ作業を始めたときも、失敗として返る。
            failure = error
        }
        let deadline = Date(timeIntervalSinceNow: startupLimit)
        while try !herdr.agents().contains(where: { $0.workspaceId == workspace.workspace }) {
            guard Date() < deadline, failure.map({ ["timeout", "agent_not_ready"].contains($0.code) }) != false else {
                let reason = failure.map { "(\($0.message))" } ?? ""
                throw ToddError(.failed, "作業場は作りましたが、\(agent.name)が起動しませんでした\(reason)。作業場を開いて確かめてください")
            }
            usleep(300_000)
        }
        // 前回のAIの記録を持ち越さない。
        var started = workspace
        (started.hasWorked, started.verdict) = (false, nil)
        try save(started)
    }

    /// 依頼文は作業フォルダに置く。ほかの場所に置くと、AIが読む前に許可を求める。
    private func writeRequest(_ text: String, in folder: URL) throws {
        let hidden = folder.appending(path: ".todd", directoryHint: .isDirectory)
        // リンクをたどって、ほかの場所に書き込まないようにする。
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.appending(path: ".todd").path)) != nil {
            throw ToddError(.failed, "作業フォルダの .todd がリンクになっているため、依頼文を書けません")
        }
        // 自分自身も含めて無視させる。リポジトリの設定を変えずに、コミットの対象から外せる。
        for (name, content) in [(".gitignore", "*\n"), ("request.md", text)] {
            try Files.write(Data(content.utf8), to: hidden.appending(path: name), temporary: paths.temporary)
        }
    }

    // MARK: 表示と片付け

    /// 作業場をherdrで選び、herdrを表示しているターミナルを前面に出す。
    public func open(_ id: String, environment: [String: String]) throws {
        try exclusively(id) {
            let (record, item) = try existing(id)
            let herdr = Herdr(environment: environment)
            try translated { try herdr.focus(try reopen(record, item, herdr).workspace) }
        }
        guard let terminal = TerminalApp.showingHerdr() else {
            throw ToddError(.failed, "作業場を選びましたが、herdrを表示しているターミナルが見つかりません。ターミナルで herdr を実行してください")
        }
        try TerminalApp.activate(terminal)
    }

    /// ワークスペースとworktreeを消す。未コミットの変更があれば中止する。ブランチと、タスク用のフォルダは残す。
    public func clean(_ id: String, environment: [String: String]) throws {
        try exclusively(id) {
            let (record, item) = try existing(id)
            let herdr = Herdr(environment: environment)
            try translated {
                let current = try find(record, herdr)
                if let current, try herdr.agents().contains(where: { $0.workspaceId == current && $0.agentStatus == .working }) {
                    throw ToddError(.failed, "AIが作業中です。止めてから片付けてください")
                }
                if record.repository == nil {
                    if let current { try herdr.close(current) }
                } else if FileManager.default.fileExists(atPath: record.path) {
                    try herdr.removeWorktree(try current ?? reopen(record, item, herdr).workspace)
                } else if let current {
                    try herdr.close(current)
                }
            }
            if let item, !item.isDone, let verdict = record.verdict, item.waiting?.rawValue == verdict { try tasks.setWaiting(id, nil) }
            try forget(record)
        }
    }

    private func existing(_ id: String) throws -> (Workspace, TaskItem?) {
        guard let record = try workspace(of: id) else { throw ToddError(.notFound, "このMacには、このタスクの作業場がありません") }
        return (try verified(record), try tasks.snapshot()[id])
    }

    /// 記録された場所を確かめる。
    ///
    /// `state.sqlite` はCodexのチャットからも書き換えられる。そのまま信用すると、
    /// リポジトリの承認を通さずに、別の場所でAIやGitのhookを動かせてしまう。
    private func verified(_ record: Workspace) throws -> Workspace {
        guard let repository = record.repository else {
            if FileManager.default.fileExists(atPath: record.path) { try requireWorkFolder(record.path, of: record.task) }
            return record
        }
        guard try approvals.isApproved(path: repository) else {
            throw ToddError(.confirmationRequired, "作業場のリポジトリが、このMacで認めたものではありません: \(repository)")
        }
        guard FileManager.default.fileExists(atPath: record.path) else { return record }
        var record = record
        // 確かめたあとにリンク先を変えられないように、以後は実際の場所を使う。
        record.path = Self.canonical(record.path)
        guard Self.isWorktree(record.path, of: repository) else {
            throw ToddError(.failed, "作業場の場所が、リポジトリのworktreeではありません: \(record.path)")
        }
        return record
    }

    /// 同期フォルダの中なので、別の端末から、外の場所へのリンクを置かれるおそれがある。
    private func requireWorkFolder(_ path: String, of task: String) throws {
        let expected = URL(filePath: Self.canonical(paths.dataRoot.path)).appending(path: "work").appending(path: task).path
        guard Self.canonical(path) == expected else {
            throw ToddError(.failed, "作業フォルダが、タスク用の場所ではないか、リンクになっています: \(path)")
        }
    }

    /// リポジトリの側にも登録があるworktreeかを調べる。フォルダの側の記述だけなら、誰でも書ける。
    private static func isWorktree(_ path: String, of repository: String) -> Bool {
        func read(_ file: URL) -> String? {
            (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func resolve(_ path: String, from folder: URL) -> String {
            canonical(path.hasPrefix("/") ? path : folder.appending(path: path).path)
        }
        func gitFolder(_ checkout: URL) -> URL? {
            let git = checkout.appending(path: ".git")
            guard let text = read(git) else { return URL(filePath: canonical(git.path)) }
            guard text.hasPrefix("gitdir: ") else { return nil }
            return URL(filePath: resolve(String(text.dropFirst(8)), from: checkout))
        }
        guard let own = gitFolder(URL(filePath: path)), let main = gitFolder(URL(filePath: repository)) else { return false }
        // 認めたリポジトリ自体がworktreeのこともある。
        let common = read(main.appending(path: "commondir")).map { resolve($0, from: main) } ?? main.path
        return own.deletingLastPathComponent().path == URL(filePath: common).appending(path: "worktrees").path
            && read(own.appending(path: "gitdir")).map { resolve($0, from: own) } == canonical(path + "/.git")
    }

    /// herdrで閉じられていたら開き直す。
    private func reopen(_ record: Workspace, _ item: TaskItem?, _ herdr: Herdr) throws -> Workspace {
        if try find(record, herdr) != nil { return record }
        let label = item?.title ?? record.task
        let opened = try record.repository.map { try herdr.openWorktree(repository: $0, path: record.path, label: label) }
            ?? herdr.createWorkspace(folder: record.path, label: label)
        var record = record
        record.workspace = opened.workspace.workspaceId
        try save(record)
        return record
    }

    /// herdrの記録が作り直されると、同じIDが別の作業場を指すことがある。場所も一致するものだけを使う。
    private func find(_ record: Workspace, _ herdr: Herdr) throws -> String? {
        guard let found = try herdr.workspaces().first(where: { $0.workspaceId == record.workspace }) else { return nil }
        let path = Self.canonical(record.path)
        let matches = if record.repository != nil {
            found.worktree.map { Self.canonical($0.checkoutPath) } == path
        } else {
            try herdr.panes().contains { $0.workspaceId == record.workspace && $0.cwd.map(Self.canonical)?.hasPrefix(path) == true }
        }
        return matches ? record.workspace : nil
    }

    private static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: 待ち状態

    /// herdrに状態を問い合わせ、判定が変わったタスクの待ち状態を書き換える。書き換えたら `true` を返す。
    ///
    /// herdrが動いていない間は、何も変えない。
    @discardableResult
    public func refresh(environment: [String: String]) throws -> Bool {
        guard try !all().isEmpty else { return false }
        let agents: [Herdr.Agent]
        do {
            agents = try Herdr(environment: environment).agents()
        } catch let failure as Herdr.Failure where ["server_not_running", "herdr_not_found"].contains(failure.code) {
            return false
        } catch let failure as Herdr.Failure {
            throw failure.error
        }
        // GUIとCLIが同時に判定して、古い結果を書き戻さないようにする。
        return try FileLock.withLock(at: paths.locks.appending(path: "workspaces.lock")) {
            var changed = false
            let snapshot = try tasks.snapshot()
            for var record in try all() {
                let before = record
                let own = agents.filter { $0.workspaceId == record.workspace }
                if own.contains(where: { $0.agentStatus == .working || $0.hasWorked }) { record.hasWorked = true }
                let item = snapshot[record.task]
                if item?.isDone != false {
                    // 完了を取り消したら、そのときの状態から判定し直す。
                    record.verdict = nil
                } else if let verdict = Self.verdict(own.map(\.agentStatus), hasWorked: record.hasWorked, last: record.verdict),
                          verdict.rawValue != record.verdict {
                    try tasks.setWaiting(record.task, verdict)
                    record.verdict = verdict.rawValue
                    changed = true
                }
                // 判定の間に片付けられた記録を、復活させない。
                if record != before {
                    _ = try queue.write { [record] db in
                        try Workspace.filter(key: record.task)
                            .updateAll(db, Column("hasWorked").set(to: record.hasWorked), Column("verdict").set(to: record.verdict))
                    }
                }
            }
            return changed
        }
    }

    static func verdict(_ statuses: [Herdr.Status], hasWorked: Bool, last: String?) -> WaitingState? {
        if statuses.isEmpty { return last == WaitingState.ai.rawValue ? .owner : nil }
        // 起動した直後にも、信頼の確認で止まることがある。
        if statuses.contains(.blocked) { return .owner }
        if statuses.contains(.working) { return .ai }
        // 起動した直後のidleを、作業が終わったと誤らないようにする。
        if statuses.contains(.done) || (hasWorked && statuses.contains(.idle)) { return .owner }
        return nil
    }

    // MARK: 記録

    private func save(_ record: Workspace) throws {
        try queue.write { try record.save($0) }
        ChangeNotification.post()
    }

    private func forget(_ record: Workspace) throws {
        _ = try queue.write { try record.delete($0) }
        try? FileManager.default.removeItem(at: paths.workspaceSettings(record.task))
        ChangeNotification.post()
    }

    /// 同じタスクの作業場を、二重に作らないようにする。
    private func exclusively(_ id: String, _ work: () throws -> Void) throws {
        guard let claim = try AppClaim(paths.locks.appending(path: "workspace-\(id).lock")) else {
            throw ToddError(.failed, "この作業場は、ほかで操作中です")
        }
        defer { withExtendedLifetime(claim) {} }
        try work()
    }

    private func translated<Value>(_ work: () throws -> Value) throws -> Value {
        do {
            return try work()
        } catch let failure as Herdr.Failure {
            throw failure.error
        }
    }
}
