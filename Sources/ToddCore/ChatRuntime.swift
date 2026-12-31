import Foundation

/// タブで動くAIの端末。
public struct RunningAgent: Equatable, Sendable {
    public enum State: String, Decodable, Sendable { case idle, working, blocked, done }

    public let id: String
    public let isLive: Bool
    public let exitCode: Int?
    /// AIが伝えた状態。まだ分からなければ `nil`。
    public let state: State?
    /// 端末を画面に表示するコマンド
    public let attach: [String]

    init(_ terminal: TerminalPlugin.Terminal, tab: ChatTab) {
        (id, isLive, exitCode, attach) = (terminal.id, terminal.isLive, terminal.exitCode, terminal.attach)
        // プラグインが状態を伝えなければ、hookの記録から判断する。
        state = terminal.state ?? (tab.needsPermission ? .blocked : tab.isWorking ? .working : tab.hasConversation ? .done : nil)
    }
}

/// タブのAIを端末のプラグインで動かし、その状態をタスクに反映する。GUIとCLIの両方が使う。
///
/// AIはアプリを終了しても動き続ける。どの端末がどのタブのものかは、プラグインが覚えておく。
public struct ChatRuntime: Sendable {
    private let tasks: TaskStore
    private let chats: ChatStore
    private let cli: String
    public let environment: [String: String]
    /// 作業場の操作には端末が要らないので、使えない理由は、端末を使うときに知らせる。
    private let loaded: Result<TerminalPlugin, any Error>
    /// 起動したときに選ばれていたプラグイン
    public let choice: TerminalSelection.Choice?
    public var workspaces: Workspaces { Workspaces(paths: tasks.paths, environment: environment) }

    public init(tasks: TaskStore, chats: ChatStore, cli: String, environment: [String: String]) {
        (self.tasks, self.chats, self.cli, self.environment) = (tasks, chats, cli, environment)
        let selection = TerminalSelection(paths: tasks.paths)
        choice = try? selection.read()
        loaded = Result { try selection.load(environment: environment) }
    }

    private func plugin() throws -> TerminalPlugin { try loaded.get() }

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
        var workspace: Workspace?
        if tab.kind == .work {
            guard let task = tab.task, let item = try tasks.snapshot()[task] else { throw ToddError(.notFound, "タスクが見つかりません") }
            workspace = try workspaces.prepare(item)
        }
        let folder = workspace?.path ?? tasks.paths.dataRoot.path
        // Codexは、信頼したフォルダの .codex に書かれたコマンドを実行する。同期フォルダには別の端末からも書き込める。
        if tab.agent == .codex, workspace?.repository == nil,
           FileManager.default.fileExists(atPath: URL(filePath: folder).appending(path: ".codex").path) {
            throw ToddError(.failed, "\(folder) に .codex があります。中のコマンドが実行されるおそれがあるため、起動しません")
        }
        // 端末を動かすツールがAIの中から起動されていると、そのAIに固有の値を引き継いでしまう。
        let inherited = AgentEnvironment.hostVariables.filter { environment[$0] == nil }
        let placement = Self.place(tab, try tasks.snapshot())
        let terminal = try plugin().start(.init(
            tab: tab.id, group: placement.group, name: "todd-\(tab.kind.rawValue)-\(tab.id.suffix(8))",
            command: [executable] + AgentCommand(tab, cli: cli, paths: tasks.paths, workspace: workspace).arguments, folder: folder,
            environment: AgentEnvironment.environment(for: tab, base: environment, cli: cli, paths: tasks.paths),
            unsetEnvironment: inherited, size: size
        ))
        return RunningAgent(terminal, tab: tab)
    }

    /// 端末を止めて、一覧からも消す。
    public func terminate(_ tab: String) throws { try plugin().stop(tab) }

    /// タブのAIを止め、記録を消す。作業場は残すので、また作業を始めると、そこから続けられる。
    public func close(_ tab: ChatTab) throws {
        try terminate(tab.id)
        try chats.remove(tab.id)
        try clearWaiting(tab)
    }

    /// 作業を続けるAIがいなくなるので、自動で付けた待ち状態を消す。オーナーが直した値は残す。
    private func clearWaiting(_ tab: ChatTab) throws {
        guard tab.kind == .work, let verdict = tab.verdict, let item = try tab.task.flatMap({ try tasks.snapshot()[$0] }),
              !item.isDone, item.waiting == verdict else { return }
        try tasks.setWaiting(item.id, nil)
    }

    // MARK: 外のアプリ

    /// 外のアプリで開くボタンの名前。開けないプラグインなら `nil`。
    public var openLabel: String? { (try? plugin())?.plugin.manifest.terminal?.openLabel }

    /// 外のアプリでの場所。チャットは1つにまとめ、作業はタスクごとに分ける。
    static func place(_ tab: ChatTab, _ snapshot: TaskSnapshot) -> TerminalPlugin.Placement {
        let task = String((tab.task.flatMap { snapshot[$0]?.title } ?? "").prefix(60))
        let group = tab.kind == .work
            ? TerminalPlugin.Group(id: "todd-\(tab.task ?? tab.id)", name: task.isEmpty ? "作業" : task) : .init(id: "todd", name: "TODD")
        let title = switch tab.kind {
        case .resident, .manual: tab.agent.name
        case .draft: "作成: \(task)"
        case .grill: "Grill: \(task)"
        case .work: "作業"
        }
        return .init(tab: tab.id, group: group, title: title)
    }

    /// 動いているAIを、外のアプリにも名前を付けて並べる。まだできない分が残っていれば `false` を返す。
    public func arrange(_ agents: [String: RunningAgent]) throws -> Bool {
        let snapshot = try tasks.snapshot()
        return try plugin().arrange(chats.tabs().filter { agents[$0.id]?.isLive == true }.map { Self.place($0, snapshot) })
    }

    /// タブの端末を外のアプリで開く。
    public func open(_ tab: String) throws {
        guard let tab = try chats.tab(tab) else { throw ToddError(.notFound, "タブが見つかりません") }
        try plugin().open(tab.id, in: Self.place(tab, tasks.snapshot()).group)
    }

    // MARK: プラグインの切り替え

    /// 動いているAIの名前。切り替えの確認に使う。
    public func runningNames() throws -> [String] {
        let agents = try agents(), snapshot = try tasks.snapshot()
        return try chats.tabs().filter { agents[$0.id]?.isLive == true }.map { tab in
            let place = Self.place(tab, snapshot)
            return Plugin.visible(tab.kind == .work ? "作業: \(place.group.name)" : place.title)
        }
    }

    /// いまのプラグインで動くAIを止めて、別のプラグインに切り替える。タブと会話は残る。
    ///
    /// いまのプラグインが壊れていても切り替えられるように、`force` なら、止められなくても続ける。
    public func switchTerminal(to plugin: Plugin, _ configuration: PluginConfiguration?, force: Bool = false) throws {
        func stopAll() throws {
            do {
                for id in try agents().keys { try terminate(id) }
            } catch {
                guard force else { throw error }
            }
        }
        try stopAll()
        try TerminalSelection(paths: tasks.paths).choose(plugin, configuration)
        // 止めている間に、アプリが起動したAIも止める。同じプラグインなら、切り替え後に起動したものと区別できないので残す。
        if plugin.id != choice?.plugin { try stopAll() }
    }

    /// 作業のAIの状態から、タスクの待ち状態を決める。
    ///
    /// 判定が前回と変わったときだけ書き換えるので、オーナーが直した値は、次に変わるまで残る。
    public func updateWaiting(_ agents: [String: RunningAgent]) throws {
        let tabs = try chats.tabs().filter { $0.kind == .work }
        guard !tabs.isEmpty else { return }
        let snapshot = try tasks.snapshot()
        for tab in tabs {
            guard let task = tab.task else { continue }
            var verdict: WaitingState?
            if snapshot[task]?.isDone == false {
                verdict = Self.verdict(agents[tab.id], last: tab.verdict)
                guard let verdict, verdict != tab.verdict else { continue }
                try tasks.setWaiting(task, verdict)
            }
            // 完了を取り消したら、そのときの状態から判定し直す。
            if verdict != tab.verdict { try chats.record(verdict, for: tab.id) }
        }
    }

    static func verdict(_ agent: RunningAgent?, last: WaitingState?) -> WaitingState? {
        guard let agent, agent.isLive else { return last == .ai ? .owner : nil }
        return switch agent.state {
        case .working: .ai
        case .blocked, .done: .owner
        case .idle, nil: nil
        }
    }

    /// 作業場を片付ける。未コミットの変更があるか、AIが作業中なら中止する。
    public func clean(_ task: String) throws {
        guard try workspaces.all()[task] != nil else { throw ToddError(.notFound, "このMacには、このタスクの作業場がありません") }
        let tabs = try chats.tabs().filter { $0.kind == .work && $0.task == task }
        let agents = try agents()
        guard !tabs.contains(where: { agents[$0.id]?.isLive == true && agents[$0.id]?.state == .working }) else {
            throw ToddError(.failed, "AIが作業中です。止めてから片付けてください")
        }
        try workspaces.requireClean(task)
        for tab in tabs {
            // 先にタブを閉じる扱いにして、アプリがAIの終了と誤って表示しないようにする。
            try chats.requestClose(tab.id)
            try terminate(tab.id)
        }
        try workspaces.remove(task)
        if let tab = tabs.last { try clearWaiting(tab) }
    }
}
