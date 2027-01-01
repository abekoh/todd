import Foundation
import GRDB

/// 応答がどう終わったか
public enum AgentOutcome: String, Codable, Sendable, DatabaseValueConvertible { case finished, failed, interrupted }

/// hookから分かる、AIの進み具合。TODDのタブと、オーナーが自分で開いたAIで共通に使う。
protocol AgentProgress {
    var hasConversation: Bool { get set }
    var needsPermission: Bool { get set }
    var isWorking: Bool { get set }
    var outcome: AgentOutcome? { get set }
    var resumes: Int { get set }
}

extension AgentProgress {
    mutating func follow(_ event: ChatEvent) {
        switch event.name {
        case "SessionStart":
            // 応答の途中で会話を要約したときにも届く。
            guard event.source != "compact" else { return }
            isWorking = false
            hasConversation = !["startup", "clear"].contains(event.source)
        case "UserPromptSubmit":
            hasConversation = true
            resume()
        case "PostToolUse":
            // ツールを使うたびに届くので、許可を待っていたときと、止まったあとに自分で動き出したときだけ書き換える。
            if needsPermission || !isWorking { resume() }
        case "PermissionRequest": needsPermission = true
        case "Notification": if event.notification == "permission_prompt" { needsPermission = true }
        case "Stop": end(.finished)
        case "StopFailure": end(.failed)
        case "Interrupt": end(.interrupted)
        default: break
        }
    }

    private mutating func resume() {
        (isWorking, needsPermission, outcome) = (true, false, nil)
        resumes += 1
    }

    private mutating func end(_ outcome: AgentOutcome) { (isWorking, needsPermission, self.outcome) = (false, false, outcome) }

    /// hookの記録だけから判断した状態
    var recordedState: RunningAgent.State? { needsPermission ? .blocked : isWorking ? .working : hasConversation ? .done : nil }
}

/// 作業場でオーナーが自分で開いたAI。TODDは起動も停止もせず、hookで届いた状態だけを持つ。
public struct AgentSession: Codable, Equatable, Identifiable, Sendable, FetchableRecord, PersistableRecord, AgentProgress {
    public static let databaseTableName = "agent_sessions"

    /// AIの会話ID
    public let id: String
    /// 同期フォルダの場所
    let folder: String
    public let task: String
    public let repository: String?
    public let agent: ChatAgent
    /// 作業場の場所
    let workspace: String
    /// 端末のプラグインでの端末のID。外のアプリで開くために使う。プラグインの外で開いたAIなら `nil`。
    public var terminal: String?
    var process: Int?
    var processStartedAt: Int?
    var hasConversation = false
    var needsPermission = false
    var isWorking = false
    var outcome: AgentOutcome?
    var resumes = 0
    /// AIが終わりを伝えたか
    var isEnded = false
    var verdict: WaitingState?

    public var state: RunningAgent.State? { recordedState }
    /// もう動いていないか
    public var isOver: Bool { isEnded || hasCrashed }
    /// 終わりを伝えないまま、プロセスがなくなったか
    public var hasCrashed: Bool {
        guard !isEnded, let process, let processStartedAt else { return false }
        return !AgentProcess.isRunning(Int32(process), startedAt: processStartedAt)
    }
}

/// 登録したhook(`todd hook --agent`)の処理。
public struct WorkHooks {
    private let event: ChatEvent
    private let agent: ChatAgent
    private let paths: ToddPaths
    private let environment: [String: String]
    private let process: AgentProcess?

    /// AIに返すJSON。何も指示しなければ `nil`。
    ///
    /// すべてのAIから呼ばれるので、作業場の外なら、できるだけ早く何もせずに終わる。
    public static func respond(
        to input: Data, agent: ChatAgent, tab: String?, environment: [String: String], process: AgentProcess?, paths: () throws -> ToddPaths
    ) throws -> Data? {
        guard process?.isNested != true, agent == .claude || environment["CLAUDECODE"] == nil else { return nil }
        let event = try JSONDecoder().decode(ChatEvent.self, from: input)
        let found = event.cwd.flatMap(WorkMarker.find)
        // 作業場の外へ移ったAIは、会話IDで見分ける。ツールを使うたびに届くものは、そこまで調べない。
        guard tab != nil || found != nil || event.name != "PostToolUse" else { return nil }
        let paths = try paths()
        guard FileManager.default.fileExists(atPath: paths.state.path) else { return nil }
        let hooks = WorkHooks(event: event, agent: agent, paths: paths, environment: environment, process: process)
        let chats = try ChatStore(paths: paths)
        return try tab.map { try hooks.follow(tab: $0, chats) } ?? hooks.follow(found, chats)
    }

    /// TODDが起動したAI。チャットのAIには起動の引数でhookを渡しているので、ここでは扱わない。
    private func follow(tab id: String, _ chats: ChatStore) throws -> Data? {
        // 終わりは端末から分かる。ここで受けると、止めたあとに届いて、動いているように見えてしまう。
        guard event.name != "SessionEnd", let tab = try chats.tab(id), tab.kind == .work, let task = tab.task, tab.isOwn(event) else { return nil }
        if ["SessionStart", "UserPromptSubmit", "Stop"].contains(event.name) {
            let tasks = try TaskStore(paths: paths), reports = WorkReports(tasks: tasks, chats: chats, environment: environment)
            if let workspace = try reports.workspaces.all()[task]?.first(where: { $0.repository == tab.repository }),
               let reminder = try remind(task, workspace, reports) { return reminder }
        }
        try chats.handle(event, tab: id)
        return nil
    }

    /// オーナーが自分で開いたAI
    private func follow(_ found: (marker: WorkMarker, folder: String)?, _ chats: ChatStore) throws -> Data? {
        guard let id = event.session, AgentCommand.isSession(id) else { return nil }
        var session = try chats.session(id)
        if session == nil {
            guard let found, event.name != "SessionEnd" else { return nil }
            let tasks = try TaskStore(paths: paths), workspaces = Workspaces(tasks: tasks, environment: environment)
            guard let workspace = try workspaces.confirmed(found.marker, at: found.folder) else { return nil }
            let variable = try? TerminalSelection(tasks: tasks).load(environment: environment).plugin.manifest.terminal?.idVariable
            session = AgentSession(
                id: id, folder: paths.dataRoot.path, task: found.marker.task, repository: workspace.repository, agent: agent, workspace: workspace.path,
                terminal: variable.flatMap { environment[$0] }
            )
        }
        guard var session, session.folder == paths.dataRoot.path else { return nil }
        // 同じ会話を別のプロセスで再開することがある。
        if let process { (session.process, session.processStartedAt) = (Int(process.id), process.startedAt) }
        if ["SessionStart", "UserPromptSubmit", "Stop"].contains(event.name) {
            let reports = WorkReports(tasks: try TaskStore(paths: paths), chats: chats, environment: environment)
            if let reminder = try remind(session.task, Workspace(path: session.workspace, repository: session.repository), reports) { return reminder }
        }
        try chats.follow(event, session)
        return nil
    }

    /// 進み具合を書かないままファイルを変えて応答を終えようとしたら、書くよう頼む。続けて頼むのは1度だけにする。
    private func remind(_ task: String, _ workspace: Workspace, _ reports: WorkReports) throws -> Data? {
        guard event.name == "Stop" else {
            try reports.begin(workspace)
            return nil
        }
        guard !event.isContinued, !event.hasBackgroundWork else {
            // 頼んでも書かなかった分を、次の応答でまた求めないようにする。
            if event.isContinued { try reports.record(workspace) }
            return nil
        }
        guard try reports.isOverdue(task, workspace) else { return nil }
        struct Block: Encodable { let decision = "block", reason: String }
        return try JSONEncoder().encode(Block(reason: try reports.request(task, workspace)))
    }
}

/// 進み具合を書いたときの、作業場の内容の記録。
public struct WorkReports {
    let tasks: TaskStore
    let chats: ChatStore
    let environment: [String: String]
    var workspaces: Workspaces { Workspaces(tasks: tasks, environment: environment) }

    public init(tasks: TaskStore, chats: ChatStore, environment: [String: String]) {
        (self.tasks, self.chats, self.environment) = (tasks, chats, environment)
    }

    /// StatusかLogsが書かれたときに呼ぶ。書いたAIの作業場が分からなければ、タスクの作業場すべてを書いたものとみなす。
    public func reported(_ task: String, tab: String?, folder: String) throws {
        var local = try workspaces.all()[task] ?? []
        if let tab = try tab.flatMap(chats.tab), tab.kind == .work, tab.task == task {
            local.removeAll { $0.repository != tab.repository }
        } else if let found = WorkMarker.find(from: folder), found.marker.task == task, let workspace = try workspaces.confirmed(found.marker, at: found.folder) {
            local = [workspace]
        }
        for workspace in local { try record(workspace) }
    }

    /// 初めて動くAIには、そのときの内容を起点にする。
    func begin(_ workspace: Workspace) throws { if try chats.report(of: workspace.path) == nil { try record(workspace) } }

    func record(_ workspace: Workspace) throws {
        if let fingerprint = WorkFingerprint.of(workspace, environment: environment) { try chats.setReport(fingerprint, of: workspace.path) }
    }

    func isOverdue(_ task: String, _ workspace: Workspace) throws -> Bool {
        guard try tasks.snapshot()[task]?.isDone == false, let last = try chats.report(of: workspace.path),
              let current = WorkFingerprint.of(workspace, environment: environment) else { return false }
        return last != current
    }

    func request(_ task: String, _ workspace: Workspace) throws -> String {
        let repositories = try tasks.snapshot()[task]?.workspaces.repositories ?? []
        let option = workspace.repository.flatMap { repositories.count > 1 ? " --repository \($0)" : nil } ?? ""
        return """
            前に進み具合を書いてから作業場のファイルが変わりましたが、TODDのタスクにまだ書かれていません。次の2つを実行してから、応答を終えてください。オーナーに伝えることや質問があれば、もう一度書いてください。
            - `todd task section \(task) Status\(option) --body-file -` に、終わったこと、残っていること、詰まっていることを\(option.isEmpty ? "3行以内" : "1行")で渡す。
            - `todd task log \(task) --body-file -` に、したことを1文で渡す。
            """
    }
}
