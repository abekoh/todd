import Foundation

/// タブで動くAIの端末。
public struct RunningAgent: Equatable, Sendable {
    public enum State: String, Decodable, Sendable { case idle, working, blocked, done }

    public let id: String
    public let isLive: Bool
    public let exitCode: Int?
    /// AIが伝えた状態。まだ分からなければ `nil`。
    public let state: State?
    /// エラーや強制終了で、AIが自分から終わったか。オーナーが外のアプリで閉じたときは `false`。
    public let hasCrashed: Bool
    /// 端末を画面に表示するコマンド
    public let attach: [String]
    /// 起動はできたが、オーナーに知らせたいこと
    public internal(set) var notice: String?

    init(_ terminal: TerminalPlugin.Terminal, tab: ChatTab) {
        (id, isLive, exitCode, attach) = (terminal.id, terminal.isLive, terminal.exitCode, terminal.attach)
        hasCrashed = !terminal.isLive && terminal.wasKilled != true && terminal.exitCode != 0
        // プラグインが状態を伝えなければ、hookの記録から判断する。
        state = terminal.state ?? tab.recordedState
    }
}

/// タブのAIを端末のプラグインで動かし、その状態をタスクに反映する。GUIとCLIの両方が使う。
///
/// AIはアプリを終了しても動き続ける。どの端末がどのタブのものかは、プラグインが覚えておく。
public struct ChatRuntime: Sendable {
    let tasks: TaskStore
    let chats: ChatStore
    private let cli: String
    public let environment: [String: String]
    /// 作業場の操作には端末が要らないので、使えない理由は、端末を使うときに知らせる。
    private let loaded: Result<TerminalPlugin, any Error>
    private let selection: TerminalSelection
    /// 作ったときに使用中だったプラグインと、その設定
    public let choice: TerminalSelection.Choice?
    private var repositories: GhqRepositories { GhqRepositories(paths: tasks.paths, environment: environment) }
    public var workspaces: Workspaces { Workspaces(tasks: tasks, environment: environment) }

    public init(tasks: TaskStore, chats: ChatStore, cli: String, environment: [String: String]) {
        (self.tasks, self.chats, self.cli, self.environment) = (tasks, chats, cli, environment)
        let selection = TerminalSelection(tasks: tasks)
        self.selection = selection
        choice = try? selection.current()
        loaded = Result { try selection.load(environment: environment) }
    }

    func plugin() throws -> TerminalPlugin { try loaded.get() }

    /// タブのIDごとの端末
    public func agents() throws -> [String: RunningAgent] {
        let terminals = try plugin().terminals()
        guard !terminals.isEmpty else { return [:] }
        let tabs = Dictionary(uniqueKeysWithValues: try chats.tabs().map { ($0.id, $0) })
        var result: [String: RunningAgent] = [:]
        for terminal in terminals {
            guard let tab = tabs[terminal.tab] else { continue }
            // 起動し直した直後は、終わった端末も残っている。
            if terminal.isLive || result[tab.id]?.isLive != true { result[tab.id] = RunningAgent(terminal, tab: tab) }
        }
        return result
    }

    /// タブのAIを起動する。作業のタブでは、先に作業場を用意する。
    public func launch(_ tab: ChatTab, size: TerminalSize) throws -> RunningAgent {
        guard let executable = AgentEnvironment.locate(tab.agent.rawValue, in: environment) else {
            throw ToddError(.failed, "\(tab.agent.rawValue) コマンドが見つかりません")
        }
        var tab = tab
        // 会話を再開するときは、続きなので記録しない。
        let beginning: String? = switch tab.kind {
        case .grill where tab.stage == nil: "Grillを始めた"
        case .work where !tab.hasConversation: "\(tab.agent.name)が作業を始めた"
        default: nil
        }
        if tab.kind == .grill, tab.stage == nil {
            // 調べられなければ、そのままGrillを始める。
            let needsLocating = !tab.hasConversation && tab.task.flatMap { try? workspaces.needsLocating($0) } == true
            tab.stage = needsLocating ? .locating : .interviewing
            try chats.record(tab.stage!, for: tab.id)
        }
        var workspace: Workspace?, notice: String?, others: [AgentCommand.Peer] = []
        if tab.kind == .work {
            guard let task = tab.task else { throw ToddError(.notFound, "タスクが見つかりません") }
            (workspace, notice) = try workspaces.prepare(task, repository: tab.repository)
            let local = try workspaces.verified(task)
            others = (try tasks.snapshot()[task]?.workspaces.repositories ?? [])
                .filter { $0 != tab.repository && TaskWorkspace.isValid(repository: $0) }
                .map { name in .init(repository: name, path: local.first { $0.repository == name }?.path) }
        }
        // 調べる場所を足せなくても、Grillは始められるようにする。
        var references = tab.kind == .grill ? tab.task.flatMap { try? workspaces.references($0) } ?? [] : []
        // Grill中に足したものは、いまもghqが管理しているものだけを読ませる。
        var added: [Workspace] = []
        if tab.kind == .grill, let names = tab.addedRepositories, let known = try? repositories.all() {
            for name in names {
                guard let path = known[name] else { continue }
                let reference = Workspace(path: path, repository: name)
                if !references.contains(where: { $0.path == path }) { references.append(reference) }
                if tab.unreadRepositories?.contains(name) == true { added.append(reference) }
            }
        }
        let folder = workspace?.path ?? tasks.paths.dataRoot.path
        // 調べられなくても、AIは起動する。
        let sources = [.draft, .grill].contains(tab.kind)
            ? tab.task.flatMap { task in try? TimelineStore(paths: tasks.paths).sources(of: task) } ?? [] : []
        // Codexは、信頼したフォルダの .codex に書かれたコマンドを実行する。同期フォルダには別の端末からも書き込める。
        if tab.agent == .codex, workspace?.repository == nil,
           FileManager.default.fileExists(atPath: URL(filePath: folder).appending(path: ".codex").path) {
            throw ToddError(.failed, "\(folder) に .codex があります。中のコマンドが実行されるおそれがあるため、起動しません")
        }
        var owner: Plugin?, otherPlugins: [String] = []
        if tab.kind == .plugin {
            // 許可するコマンドは、起動するたびに、いまの宣言から決める。依頼文の応答では増やせない。
            let catalog = PluginCatalog(paths: tasks.paths)
            owner = PluginHost.enabled(catalog, try tasks.configuration().plugins).first { $0.id == tab.plugin }
            guard owner != nil else { throw ToddError(.failed, "このチャットを始めたプラグインが、無効か削除されています") }
            otherPlugins = catalog.timeline.map(\.id).filter { $0 != tab.plugin }
        }
        // 端末を動かすツールがAIの中から起動されていると、そのAIに固有の値を引き継いでしまう。
        let inherited = AgentEnvironment.hostVariables.filter { environment[$0] == nil }
        let placement = Self.place(tab, try tasks.snapshot())
        try begin()
        let terminal = try plugin().start(.init(
            tab: tab.id, group: placement.group, name: "todd-\(tab.kind.rawValue)-\(tab.id.suffix(8))",
            command: [executable] + AgentCommand(tab, cli: cli, paths: tasks.paths, workspace: workspace, others: others, references: references, added: added, sources: sources, plugin: owner, otherPlugins: otherPlugins).arguments, folder: folder,
            environment: AgentEnvironment.environment(for: tab, base: environment, cli: cli, paths: tasks.paths),
            unsetEnvironment: inherited, size: size
        ))
        if tab.kind == .grill { try chats.record(readable: references.map(\.path), for: tab.id) }
        if let beginning, let task = tab.task {
            let repositories = try tasks.snapshot()[task]?.workspaces.repositories ?? []
            let place = tab.repository.map { " (\(TaskWorkspace.label(of: $0, among: repositories)))" } ?? ""
            // 記録できなくても、起動したAIはそのまま使う。
            _ = try? tasks.addLog(task, from: "TODD", beginning + place)
            if tab.kind == .work { tasks.notify(.started, task: task) }
        }
        var agent = RunningAgent(terminal, tab: tab)
        agent.notice = notice
        return agent
    }

    /// 端末を止めて、一覧からも消す。
    public func terminate(_ tab: String) throws { try plugin().stop(tab) }

    /// 端末を止め、起動し直せるようにする。場所の特定のあとは新しい会話でGrillを始め、ほかは会話を続ける。
    public func restart(_ tab: ChatTab) throws {
        try terminate(tab.id)
        if tab.isLocating { try chats.beginInterview(tab.id) } else { try chats.reload(tab.id) }
    }

    /// タブのAIを止め、記録を消す。作業場は残すので、また作業を始めると、そこから続けられる。
    public func close(_ tab: ChatTab) throws {
        try terminate(tab.id)
        try chats.remove(tab.id)
        try clearWaiting(tab.task, [tab.verdict])
    }

    /// 作業のAIの状態を問い合わせ、タスクの待ち状態に反映する。
    @discardableResult
    public func refresh() throws -> [String: RunningAgent] {
        try exclusively {
            let agents = try agents()
            try updateWaiting(agents)
            return agents
        }
    }

    /// アプリとCLIが同時に問い合わせると、古い方の状態を書き戻してしまうので、順に行う。
    private func exclusively<T>(_ body: () throws -> T) throws -> T {
        // プラグインの応答は20秒まで待つので、それより長くする。
        try FileLock.withLock(at: tasks.paths.locks.appending(path: "agents.lock"), timeout: 25, body)
    }

    /// 終わったAIの記録を消す。異常終了したものは、オーナーが気付けるように待ち状態を残す。
    public func forget(_ sessions: [AgentSession]) throws {
        try chats.removeSessions(sessions.map(\.id))
        for (task, sessions) in Dictionary(grouping: sessions.filter { !$0.hasCrashed }, by: \.task) { try clearWaiting(task, sessions.map(\.verdict)) }
    }

    /// 作業を続けるAIがいなくなるので、自動で付けた待ち状態を、残りのAIに合わせる。オーナーが直した値は残す。
    /// 止めたAIの記録は、先に消すか、判定を消しておく。
    private func clearWaiting(_ task: String?, _ closed: [WaitingState?]) throws {
        guard let task, let item = try tasks.snapshot()[task], !item.isDone else { return }
        let rest = try chats.tabs().filter { $0.kind == .work && $0.task == task && !$0.wantsClose }.map(\.verdict)
            + chats.sessions().filter { $0.task == task }.map(\.verdict)
        guard let before = Self.combine(rest + closed), item.waiting == before else { return }
        try tasks.setWaiting(task, Self.combine(rest))
    }

    // MARK: 外のアプリ

    /// 端末のプラグイン
    public var terminal: Plugin? { try? plugin().plugin }

    /// 外のアプリでの場所。作業は作業場ごとに分ける。チャットはTODDだけで見るので、`group` を付けない。
    ///
    /// Herdr.appは、worktreeのまとまりを、もとのリポジトリの下に並べる。1つのまとまりに複数のリポジトリがあると、それができない。
    static func place(_ tab: ChatTab, _ snapshot: TaskSnapshot, _ repositories: GhqRepositories? = nil) -> TerminalPlugin.Placement {
        let task = String((tab.task.flatMap { snapshot[$0]?.title } ?? "").prefix(60))
        let group = tab.kind == .work
            ? TerminalPlugin.Group(
                id: (["todd", tab.task ?? tab.id] + (tab.repository.map { [$0.replacing("/", with: "-")] } ?? [])).joined(separator: "-"),
                name: task.isEmpty ? "作業" : task, parent: repositories.flatMap { parent(of: tab, snapshot, $0) }
            ) : nil
        let title = switch tab.kind {
        case .resident, .manual: tab.agent.name
        case .draft: "作成: \(task)"
        case .grill: "\(tab.isLocating ? "場所を特定" : "Grill"): \(task)"
        case .plugin: "\(tab.plugin ?? "プラグイン"): \(task)"
        case .work: tab.repository.map { TaskWorkspace.label(of: $0, among: snapshot[tab.task ?? ""]?.workspaces.repositories ?? []) } ?? "作業"
        }
        return .init(tab: tab.id, group: group, title: title)
    }

    private static func parent(of tab: ChatTab, _ snapshot: TaskSnapshot, _ repositories: GhqRepositories) -> TerminalPlugin.Group.Parent? {
        guard let repository = tab.repository, let path = tab.task.flatMap({ snapshot[$0] })?.workspaces[repository: repository]?.worktree,
              let worktree = repositories.worktree(at: path, of: repository) else { return nil }
        return .init(name: repository.split(separator: "/").suffix(2).joined(separator: "/"), folder: worktree.repository)
    }

    /// 動いている作業のAIを、外のアプリにも名前を付けて並べ、チャットは外す。まだできない分が残っていれば `false` を返す。
    public func arrange(_ agents: [String: RunningAgent]) throws -> Bool {
        let snapshot = try tasks.snapshot()
        return try plugin().arrange(chats.tabs().filter { agents[$0.id]?.isLive == true }.map { Self.place($0, snapshot, repositories) })
    }

    /// タブの端末を外のアプリで開く。
    public func open(_ tab: String) throws {
        guard let tab = try chats.tab(tab) else { throw ToddError(.notFound, "タブが見つかりません") }
        guard let group = Self.place(tab, try tasks.snapshot(), repositories).group else {
            throw ToddError(.failed, "チャットは、外のアプリでは開けません")
        }
        try plugin().open(tab.id, in: group)
    }

    /// オーナーが自分で開いたAIの端末を、外のアプリで開く。
    public func open(_ session: AgentSession) throws {
        guard let terminal = session.terminal else { throw ToddError(.failed, "このAIの端末は、TODDからは開けません") }
        try plugin().open(terminal: terminal)
    }

    // MARK: プラグインの切り替え

    /// 動いているAIの名前。切り替えの確認に使う。
    public func runningNames() throws -> [String] {
        let agents = try agents(), snapshot = try tasks.snapshot()
        return try chats.tabs().filter { agents[$0.id]?.isLive == true }.map { tab in
            let place = Self.place(tab, snapshot)
            guard let group = place.group else { return Plugin.visible(place.title) }
            return Plugin.visible("作業: \(group.name)\(tab.repository == nil ? "" : " (\(place.title))")")
        }
    }

    /// 使用中のプラグインを記録する。
    public func begin() throws {
        _ = try plugin()
        if let choice { try selection.begin(choice) }
    }

    /// いまのプラグインで動くAIを止めて、別のプラグインに切り替える。タブと会話は残る。
    ///
    /// `id` が `nil` なら、`config.yaml` で選ばれているものに合わせる。
    /// いまのプラグインが壊れていても切り替えられるように、`force` なら、止められなくても続ける。
    public func switchTerminal(to id: String? = nil, force: Bool = false) throws {
        func stopAll() throws {
            do {
                for id in try agents().keys { try terminate(id) }
            } catch {
                guard force else { throw error }
            }
        }
        try stopAll()
        if let id, try selection.configured().plugin != id { try tasks.updateConfiguration { $0.terminal = id } }
        try selection.release()
        // 止めている間に、アプリが起動したAIも止める。同じプラグインなら、切り替え後に起動したものと区別できないので残す。
        if try selection.configured().plugin != choice?.plugin { try stopAll() }
    }

    /// 作業のAIの状態から、タスクの待ち状態を決める。
    ///
    /// AIが複数あれば、1つでも止まっていればオーナー待ちとする。
    /// 判定が前回と変わったときだけ書き換えるので、オーナーが直した値は、次に変わるまで残る。
    func updateWaiting(_ agents: [String: RunningAgent]) throws {
        struct Source { let id: String, task: String, last: WaitingState?, next: WaitingState?, isTab: Bool }
        let sources = try chats.tabs().filter { $0.kind == .work && !$0.wantsClose }.compactMap { tab in
            tab.task.map { Source(id: tab.id, task: $0, last: tab.verdict, next: Self.verdict(agents[tab.id], last: tab.verdict), isTab: true) }
        } + chats.sessions().filter { !$0.isEnded }.map { session in
            let next = session.hasCrashed ? (session.verdict == .ai ? .owner : nil) : Self.verdict(session.state)
            return Source(id: session.id, task: session.task, last: session.verdict, next: next, isTab: false)
        }
        guard !sources.isEmpty else { return }
        let snapshot = try tasks.snapshot()
        for (task, sources) in Dictionary(grouping: sources, by: \.task) {
            // 完了を取り消したら、そのときの状態から判定し直す。
            let isOpen = snapshot[task]?.isDone == false
            let verdicts = sources.map { isOpen ? $0.next ?? $0.last : nil }
            // 止まったままのAIがいても、別のAIが新しく止まったら知らせる。
            let stopped = zip(sources, verdicts).contains { $1 == .owner && $0.last != .owner }
            if isOpen, let combined = Self.combine(verdicts), stopped || combined != Self.combine(sources.map(\.last)) {
                try tasks.setWaiting(task, combined)
            }
            for (source, verdict) in zip(sources, verdicts) where verdict != source.last {
                if source.isTab { try chats.record(verdict, for: source.id) } else { try chats.record(verdict, forSession: source.id) }
            }
        }
    }

    static func combine(_ verdicts: [WaitingState?]) -> WaitingState? {
        verdicts.contains(.owner) ? .owner : verdicts.contains(.ai) ? .ai : nil
    }

    static func verdict(_ agent: RunningAgent?, last: WaitingState?) -> WaitingState? {
        guard let agent, agent.isLive else { return last == .ai ? .owner : nil }
        return verdict(agent.state)
    }

    static func verdict(_ state: RunningAgent.State?) -> WaitingState? {
        switch state {
        case .working: .ai
        case .blocked, .done: .owner
        case .idle, nil: nil
        }
    }

    /// タスクの作業場をまとめて片付ける。未コミットの変更が1つでもあるか、AIが作業中なら、どれも消さない。
    public func clean(_ task: String) throws {
        let hasTab = try chats.tabs().contains { $0.kind == .work && $0.task == task }
        guard try hasTab || workspaces.all()[task] != nil else { throw ToddError(.notFound, "このMacには、このタスクの作業場がありません") }
        try remove(try cleanup(of: task))
        _ = try? tasks.addLog(task, from: "TODD", "作業場を片付けた")
    }

    struct Cleanup {
        let task: String
        let tabs: [ChatTab]
        let sessions: [AgentSession]
    }

    /// 端末を止める前に、片付けられるかを調べる。`afterStopping` なら、TODDが起動したAIは先に止めるので、作業中でもよい。
    func cleanup(of task: String, afterStopping: Bool = false) throws -> Cleanup {
        let tabs = try chats.tabs().filter { $0.kind == .work && $0.task == task }
        let agents = tabs.isEmpty || afterStopping ? [:] : try agents()
        guard !tabs.contains(where: { agents[$0.id]?.isLive == true && agents[$0.id]?.state == .working }) else {
            throw ToddError(.failed, "AIが作業中です。止めてから片付けてください")
        }
        let sessions = try chats.sessions().filter { $0.task == task && !$0.isEnded }
        guard !sessions.contains(where: { $0.state == .working && !$0.hasCrashed }) else {
            throw ToddError(.failed, "この作業場で開いたAIが作業中です。止めてから片付けてください")
        }
        try workspaces.requireClean(task)
        return Cleanup(task: task, tabs: tabs, sessions: sessions)
    }

    func remove(_ cleanup: Cleanup) throws {
        for tab in cleanup.tabs {
            // 先にタブを閉じる扱いにして、アプリがAIの終了と誤って表示しないようにする。
            try chats.requestClose(tab.id)
            try terminate(tab.id)
        }
        try workspaces.remove(cleanup.task)
        // 作業場がなくなるので、オーナーが開いたAIの状況も追わない。
        try chats.removeSessions(cleanup.sessions.map(\.id))
        try clearWaiting(cleanup.task, cleanup.tabs.map(\.verdict) + cleanup.sessions.map(\.verdict))
    }

    // MARK: 完全な削除

    /// ゴミ箱のタスクを、ゴミ箱にあるサブタスクとともに完全に消す。先に、AIを止めて作業場を片付ける。
    /// 1つでも片付けられなければ、どれも消さない。
    @discardableResult
    public func purge(_ id: String) throws -> [TaskItem] {
        let family = DeletedTask.family(id, in: try tasks.deletedTasks())
        // 同じIDのタスクが残っていれば、作業場はそのタスクのものなので、触らない。
        let snapshot = try tasks.snapshot()
        let targets = family.map(\.id).filter { snapshot[$0] == nil }
        for cleanup in try targets.map({ try cleanup(of: $0) }) { try remove(cleanup) }
        // 作成とGrillのタブは、端末を止められなくても消せるようにする。残ったタブは、アプリが閉じる。
        for tab in try chats.tabs() where tab.kind != .work && tab.task.map(targets.contains) == true {
            try chats.requestClose(tab.id)
            if (try? terminate(tab.id)) != nil { try chats.remove(tab.id) }
        }
        return try tasks.purge(id)
    }

    /// それぞれを完全に消す。片付けられないものは残して、理由を返す。
    public func purgeEach(_ items: [TaskItem]) -> PurgeReport {
        let ids = Set(items.map(\.id))
        var report = PurgeReport()
        // 親も消すサブタスクは、親と一緒に消える。
        for item in items where item.parent.map(ids.contains) != true {
            do {
                report.purged += try purge(item.id)
            } catch let error as ToddError where error.code == .notFound {
                // ほかの操作で、もう消されたか戻されている。
            } catch {
                report.kept.append(.init(item: item, reason: (error as? ToddError)?.message ?? error.localizedDescription))
            }
        }
        return report
    }
}

/// まとめて完全に消した結果。
public struct PurgeReport: Equatable, Sendable {
    public struct Kept: Equatable, Sendable {
        public let item: TaskItem
        public let reason: String
    }

    public internal(set) var purged: [TaskItem] = []
    public internal(set) var kept: [Kept] = []
}
