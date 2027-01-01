import Foundation

/// 作業のAIに伝える、オーナーの側で起きた出来事。
///
/// 第三者が書いた文をAIへの指示と取り違えさせないように、文は決まったものだけにする。入れるのは、形を確かめたPRのURLだけである。
struct WorkEvent: Equatable {
    /// 同じ出来事を見分ける名前。起きた日時を含むので、もう一度起きれば別の出来事になる。
    let id: String
    let text: String
    let occurredAt: Date
    /// 関係するリポジトリ。分からなければ `nil`。
    let repository: String?

    static func all(of item: TaskItem, _ pulls: [String: PullRequest]) -> [WorkEvent] {
        func id(_ name: String, _ url: String, _ date: Date) -> String { "\(name) \(url) \(Int(date.timeIntervalSince1970))" }
        return PullRequests.urls(of: item).compactMap { url in
            guard let pull = pulls[url], let endedAt = pull.endedAt else { return nil }
            let repository = url.components(separatedBy: "/pull/")[0].replacing("https://", with: "")
            return switch pull.state {
            case .open: nil
            case .merged: WorkEvent(id: id("merged", url, endedAt), text: "PRがマージされた: \(url)", occurredAt: endedAt, repository: repository)
            case .closed: WorkEvent(id: id("closed", url, endedAt), text: "PRがマージされずに閉じられた: \(url)", occurredAt: endedAt, repository: repository)
            }
        } + item.outputs.compactMap { output in
            output.confirmedAt.map {
                WorkEvent(
                    id: id("confirmed", output.url, $0), text: "登録した成果物を、オーナーが確認した。どれかは `todd task output list \(item.id)` で分かる",
                    occurredAt: $0, repository: output.repository
                )
            }
        }
    }

    /// タブのAIに伝えるもの。リポジトリを受け持つAIがいれば、そのAIにだけ伝える。
    static func pending(for tab: ChatTab, among tabs: [ChatTab], _ events: [WorkEvent], sent: Set<String>) -> [WorkEvent] {
        // 依頼したときに済んでいたことは、AIがタスクを読めば分かる。記録は秒までなので、始めた時刻もそろえる。
        let start = UUIDv7.date(of: tab.id)?.timeIntervalSince1970.rounded(.down) ?? 0
        let owners = Set(tabs.compactMap { $0.repository?.lowercased() })
        return events.filter { event in
            guard event.occurredAt.timeIntervalSince1970 >= start, !sent.contains(event.id) else { return false }
            guard let repository = event.repository?.lowercased(), owners.contains(repository) else { return true }
            return tab.repository?.lowercased() == repository
        }
    }

    static func message(_ events: [WorkEvent], task: String) -> String {
        var lines: [String] = []
        for event in events where !lines.contains(event.text) { lines.append(event.text) }
        return """
            TODDからの自動の知らせ:
            \(lines.map { "- \($0)" }.joined(separator: "\n"))
            タスク \(task) のGoalとPlanに照らして、残りがないかを確かめてください。残りがあれば進め、オーナーの判断が要るなら質問してください。なければ `todd workspace finish \(task)` で完了を宣言し、応答を終えてください。
            """
    }
}

extension ChatTab {
    /// 完了を宣言し、その応答も終えたか
    public var hasDeclaredCompletion: Bool { kind == .work && hasDeclared && !isWorking && !needsPermission }

    /// 応答を終えていて、文を送ってよいか。エラーや中断で止まったAIには送らず、オーナーが続けさせるのを待つ。
    func canReceive(_ agent: RunningAgent?) -> Bool {
        guard let agent, agent.isLive, !isWorking, !needsPermission, outcome != .failed, outcome != .interrupted else { return false }
        return switch agent.state {
        case .done: true
        // 会話を再開しただけのAIは、まだ応答していない。
        case .idle: hasStarted && hasConversation
        case .working, .blocked, nil: false
        }
    }
}

/// タスクを完了にできそうかと、その材料。画面、CLI、Herdrのmodが使う。
public struct CompletionStatus: Equatable, Sendable {
    public struct Agent: Equatable, Sendable {
        public let repository: String?
        /// 完了を宣言したか。オーナーが自分で開いたAIは宣言できないので `nil`。
        public let hasDeclared: Bool?
        public let isWorking: Bool
    }

    public struct Pull: Equatable, Sendable {
        public let url: String
        /// まだ調べていなければ `nil`
        public let last: PullRequest?
    }

    public let agents: [Agent]
    public let pulls: [Pull]
    public let outputs: [WorkOutput]
    /// 作業のAIが全員、完了を宣言したか。PRと成果物の状態は問わない。
    public let isCandidate: Bool

    public init(_ item: TaskItem, tabs: [ChatTab], sessions: [AgentSession], pulls known: [String: PullRequest]) {
        let own = tabs.filter { $0.kind == .work && $0.task == item.id && !$0.wantsClose }
        let others = sessions.filter { $0.task == item.id && !$0.isOver }
        agents = own.map { Agent(repository: $0.repository, hasDeclared: $0.hasDeclaredCompletion, isWorking: $0.isWorking || $0.needsPermission) }
            + others.map { Agent(repository: $0.repository, hasDeclared: nil, isWorking: $0.isWorking || $0.needsPermission) }
        pulls = PullRequests.urls(of: item).map { Pull(url: $0, last: known[$0]) }
        outputs = item.outputs
        isCandidate = !item.isDone && !own.isEmpty && agents.allSatisfy { $0.hasDeclared ?? !$0.isWorking }
    }
}

/// 完了にするときに、作業場も片付けられるか
public enum CleanupCheck: Equatable, Sendable {
    /// 片付けるものがない
    case nothing
    case ready(hasWorktree: Bool)
    case refused(String)
}

/// 完了の操作の結果。途中で失敗しても、済んだことは戻さない。
public struct CompletionResult: Equatable, Sendable {
    /// 終了した作業のAIの数
    public internal(set) var stopped = 0
    public internal(set) var isCleaned = false
    public internal(set) var isDone = false
    public internal(set) var failure: String?
    /// 完了にはできたが、プラグインの操作に失敗した理由
    public internal(set) var warnings: [String] = []

    public init() {}
    public init(failure: String) { self.failure = failure }
    /// AIも作業場も扱わずに、完了にした結果
    public static var completed: Self {
        var result = Self()
        result.isDone = true
        return result
    }
}

extension ChatRuntime {
    // MARK: 出来事の知らせ

    /// 作業のAIが動いているタスクの、開いているPRを調べ直す。調べられなかったものは、次の機会に回す。
    public func checkPullRequests(_ agents: [String: RunningAgent]) throws {
        let live = Set(try chats.tabs().filter { $0.kind == .work && !$0.wantsClose && agents[$0.id]?.isLive == true }.compactMap(\.task))
        guard !live.isEmpty else { return }
        let snapshot = try tasks.snapshot(), known = try chats.pullRequests()
        let urls = live.compactMap { snapshot[$0] }.filter { !$0.isDone }.flatMap(PullRequests.urls)
        let client = PullRequests(configuration: snapshot.configuration, environment: environment)
        for url in Set(urls).sorted() where known[url]?.state ?? .open == .open {
            if let pull = try? client.fetch(url) { try chats.save(pull) }
        }
    }

    /// PRの状態を調べて記録する。
    public func checkPullRequest(_ url: String) throws -> PullRequest {
        let pull = try PullRequests(configuration: tasks.configuration(), environment: environment).fetch(url)
        try chats.save(pull)
        return pull
    }

    /// 応答を終えている作業のAIに、まだ伝えていない出来事を送る。
    public func sendEvents(_ agents: [String: RunningAgent]) throws {
        let tabs = try chats.tabs().filter { $0.kind == .work && !$0.wantsClose }
        guard tabs.contains(where: { $0.canReceive(agents[$0.id]) }), try plugin().canSend else { return }
        let snapshot = try tasks.snapshot(), pulls = try chats.pullRequests()
        for tab in tabs where tab.canReceive(agents[tab.id]) {
            guard let task = tab.task, let item = snapshot[task], !item.isDone else { continue }
            let events = WorkEvent.pending(
                for: tab, among: tabs.filter { $0.task == task }, WorkEvent.all(of: item, pulls), sent: try chats.sentEvents(to: tab.id)
            )
            // ほかのAIに送っている間に動き出していたら、次の機会に回す。
            guard !events.isEmpty, try chats.tab(tab.id)?.canReceive(agents[tab.id]) == true else { continue }
            let ids = events.map(\.id)
            try chats.recordSending(ids, to: tab.id)
            do {
                if try !plugin().send(WorkEvent.message(events, task: task), to: tab.id) { try chats.cancelSending(ids, to: tab.id) }
            } catch {
                try chats.cancelSending(ids, to: tab.id)
                throw error
            }
        }
    }

    // MARK: 完了

    private func targets(_ id: String) throws -> [TaskItem] {
        let snapshot = try tasks.snapshot()
        guard let item = snapshot[id] else { throw ToddError(.notFound, "タスクが見つかりません") }
        return [item] + snapshot.subtasks(of: id).filter { !$0.isDone }
    }

    /// AIを終了したあとで、タスクと未完了のサブタスクの作業場を片付けられるかを調べる。
    public func checkCleanup(_ id: String) -> CleanupCheck {
        do {
            let ids = try targets(id).map(\.id), local = try workspaces.all()
            let hasWorktree = ids.contains { local[$0]?.contains { $0.repository != nil } == true }
            guard try hasWorktree || chats.tabs().contains(where: { $0.kind == .work && $0.task.map(ids.contains) == true }) else { return .nothing }
            for id in ids { _ = try cleanup(of: id, afterStopping: true) }
            return .ready(hasWorktree: hasWorktree)
        } catch {
            return .refused((error as? ToddError)?.message ?? error.localizedDescription)
        }
    }

    /// 端末のツールが使えないときの完了。プラグインの操作をしてから、完了にするだけにする。
    public static func completeWithoutAgents(
        _ id: String, includingSubtasks: Bool, plugins: [String], tasks: TaskStore, environment: [String: String]
    ) -> CompletionResult {
        var result = CompletionResult()
        do {
            let open = try tasks.snapshot().subtasks(of: id).filter { !$0.isDone }.map(\.id)
            guard open.isEmpty || includingSubtasks else {
                throw ToddError(.confirmationRequired, "未完了のサブタスクが増えています。画面を開き直して確かめてください")
            }
            result.warnings = try PluginHost(tasks: tasks, environment: environment).complete(open + [id], plugins: plugins)
            try tasks.complete(id, includingSubtasks: includingSubtasks)
            result.isDone = true
        } catch {
            result.failure = (error as? ToddError)?.message ?? error.localizedDescription
        }
        return result
    }

    /// 作業のAIを終了し、選ばれていれば作業場を片付けてから、タスクを完了にする。
    /// `includingSubtasks` が `false` で未完了のサブタスクがあれば、何も変えずに失敗する。
    public func complete(_ id: String, includingSubtasks: Bool, cleaning: Bool, plugins: [String] = []) -> CompletionResult {
        var result = CompletionResult()
        do {
            let ids = try targets(id).map(\.id)
            guard ids.count == 1 || includingSubtasks else {
                throw ToddError(.confirmationRequired, "未完了のサブタスクが増えています。画面を開き直して確かめてください")
            }
            // AIを止めたあとで片付けられないと分かることを減らすため、先に調べる。
            if cleaning { for id in ids { _ = try cleanup(of: id, afterStopping: true) } }
            // 失敗で完了を止めるときに、AIや作業場を変えないように、先に行う。
            if !plugins.isEmpty { result.warnings = try PluginHost(tasks: tasks, environment: environment).complete(ids, plugins: plugins) }
            let tabs = try chats.tabs().filter { $0.kind == .work && $0.task.map(ids.contains) == true }
            let agents = tabs.isEmpty ? [:] : try agents()
            for tab in tabs {
                if agents[tab.id] != nil { try terminate(tab.id) }
                if agents[tab.id]?.isLive == true { result.stopped += 1 }
                // 会話があれば、完了を取り消したあとで再開できるように残す。なければ、アプリが新しく起動してしまう。
                if !tab.hasConversation { try chats.remove(tab.id) }
            }
            if cleaning {
                let cleanups = try ids.map { try cleanup(of: $0, afterStopping: true) }, local = try workspaces.all()
                for cleanup in cleanups {
                    try remove(cleanup)
                    if local[cleanup.task] != nil { _ = try? tasks.addLog(cleanup.task, from: "TODD", "作業場を片付けた") }
                }
                result.isCleaned = true
            }
            try tasks.complete(id, includingSubtasks: includingSubtasks)
            result.isDone = true
        } catch {
            result.failure = (error as? ToddError)?.message ?? error.localizedDescription
        }
        return result
    }
}
