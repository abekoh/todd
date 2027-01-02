import AppKit
import Observation
import ToddCore

/// チャットのタブと、そこで動くAIを管理する。
///
/// タブの記録はDBにあり、CLIとAIのhookも書き換える。ここではその記録に合わせて、AIを端末のプラグインで起動し、止める。
/// AIはプラグインの用意した端末で動くので、アプリを終了しても止まらない。画面には、選んだチャットの端末だけをつなぐ。
/// チャットのAIが止まったら知らせる。作業のAIは画面に出さず、状態だけを追う。
@MainActor
@Observable
final class ChatController {
    /// ツリーと詳細に示す、AIによる作成の状態
    enum DraftState: Equatable { case running, failed }

    struct SwitchRequest {
        /// `config.yaml` の変更に合わせるときの、その内容。画面から選んだときは `nil`。
        let following: TerminalSelection.Choice?
        let plugin: String
        let name: String
        /// 切り替える先が、このMacにないか
        let isMissing: Bool
        /// 止めることになるAI。いまのプラグインに尋ねられなければ `nil`。
        let running: [String]?
        let isFromSettings: Bool
    }

    /// 作業を含む、すべてのタブ
    private(set) var tabs: [ChatTab] = []
    /// 作業場でオーナーが自分で開いたAI
    private(set) var sessions: [AgentSession] = []
    private(set) var selection: String?
    /// AIが動いていないタブと、その理由
    private(set) var stopped: [String: String] = [:]
    /// 動いているAIと、その状態
    private(set) var agents: [String: RunningAgent] = [:]
    /// 作業場を片付けているタスク
    private(set) var cleaning: Set<String> = []
    /// タスクのIDごとの、このMacの作業場
    private(set) var workspaces: [String: [Workspace]] = [:]
    /// 起動してしばらくたっても、入力を受け付けていないタブ
    private(set) var slowToStart: Set<String> = []
    /// チャットを使えない理由
    private(set) var unavailable: String?
    /// つないでいる端末のプラグイン
    private(set) var terminalTool: Plugin?
    /// 外のアプリで開くボタンの名前。開けないプラグインなら `nil`。
    var openLabel: String? { terminalTool?.openLabel }
    /// 確認を待っている、端末のプラグインの切り替え
    private(set) var switchRequest: SwitchRequest?
    /// `config.yaml` で選ばれているが、まだ切り替えていないもの
    private(set) var pendingTerminal: TerminalSelection.Choice?

    /// チャットのAIが止まったことを、オーナーに知らせる。
    @ObservationIgnored var notify: (ChatAlert) -> Void = { _ in }
    /// TODDが前面にあるか。オーナーが見ているチャットのことは知らせない。
    @ObservationIgnored var isInFront: () -> Bool = { false }
    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    /// 設定のウィンドウを操作しているか
    @ObservationIgnored var isSettingsActive: () -> Bool = { false }
    @ObservationIgnored var timelineReference: (String) -> String? = { _ in nil }
    @ObservationIgnored var taskReference: (String) -> String? = { _ in nil }

    @ObservationIgnored private let paths: ToddPaths
    @ObservationIgnored private let tasks: TaskStore
    @ObservationIgnored private let store: ChatStore
    @ObservationIgnored private let interval: TimeInterval
    @ObservationIgnored private let cli: String
    @ObservationIgnored private let startupLimit: Duration
    @ObservationIgnored private let loadEnvironment: @Sendable () async -> [String: String]
    @ObservationIgnored private var claim: AppClaim?
    @ObservationIgnored private var runtime: ChatRuntime?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var purging: Task<PurgeReport?, Never>?
    @ObservationIgnored private var agent = ChatAgent.claude
    @ObservationIgnored private var environment: [String: String]?
    @ObservationIgnored private var isConnecting = false
    /// オーナーが切り替えを見送ったもの。同じ内容では、また尋ねない。
    @ObservationIgnored private var declined: TerminalSelection.Choice?
    /// 切り替えの途中か。古いプラグインで新しくAIを起動しないようにする。
    @ObservationIgnored private var isSwitching = false
    /// 最後に接続を試みたときに使用中だったプラグイン
    private var choice: TerminalSelection.Choice?
    @ObservationIgnored private var nextArrange = Date.distantPast
    @ObservationIgnored private var attention = AttentionTracker()
    @ObservationIgnored private var arranged: [String: String] = [:]
    @ObservationIgnored private var lastFailure: String?
    /// 起動の途中のタブ
    @ObservationIgnored private var launching: Set<String> = []
    /// 起動と停止の回数。問い合わせの間に変わったら、その結果は古いので使わない。
    @ObservationIgnored private var changes = 0
    /// 画面につないだ端末。監視の対象なので、つなぎ直すと表示も変わる。
    private var terminals: [String: ChatTerminal] = [:]
    @ObservationIgnored private var lastSize = TerminalSize(cols: 100, rows: 24)
    /// 出来事をAIに送っている途中か
    @ObservationIgnored private var isDelivering = false
    @ObservationIgnored private var nextDelivery = Date.distantPast
    @ObservationIgnored private var nextPullCheck = Date.distantPast
    @ObservationIgnored private var deliveryFailure: String?
    @ObservationIgnored private var syncing: Task<Void, Never>?
    @ObservationIgnored private var needsSync = false
    /// 使用中のプラグインが入れ替わり、つなぎ直す必要があるか
    @ObservationIgnored private var needsReconnect = false
    @ObservationIgnored private var reloadingPlugins: Task<Void, Never>?
    @ObservationIgnored private var needsPlugins = false

    init(
        tasks: TaskStore, cli: String = ChatController.bundledCLI, startupLimit: Duration = .seconds(10), interval: TimeInterval = 2,
        loadEnvironment: @escaping @Sendable () async -> [String: String] = { await AgentEnvironment.shared.value }
    ) throws {
        self.tasks = tasks
        paths = tasks.paths
        self.interval = interval
        self.cli = cli
        self.startupLimit = startupLimit
        self.loadEnvironment = loadEnvironment
        store = try ChatStore(paths: tasks.paths)
        terminalPlugins = PluginCatalog(paths: tasks.paths).terminals
    }

    /// アプリに同梱した `todd`。`swift run` で起動したときは、同じフォルダにあるものを使う。
    static var bundledCLI: String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/todd")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled.path }
        return (Bundle.main.executableURL ?? bundled).deletingLastPathComponent().appending(path: "todd").path
    }

    func start(agent: ChatAgent) async {
        let environment = await loadEnvironment()
        self.agent = agent
        self.environment = environment
        await connect()
        // 状態は、端末のプラグインに短い間隔で問い合わせて調べる。1回は数十ミリ秒で終わる。
        guard !environment.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.sync() } }
        }
    }

    /// 端末のプラグインを読み込み、チャットを使えるようにする。
    func connect() async {
        guard !isConnecting, let environment else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let store = store, paths = paths, agent = agent
            if claim == nil { claim = try await background { try store.claimApp() } }
            guard claim != nil else {
                unavailable = "別のTODDがチャットを使っています"
                return
            }
            // 環境変数が空なのは、AIを動かさないテストだけである。
            guard !environment.isEmpty else { return }
            let runtime = ChatRuntime(tasks: tasks, chats: store, cli: cli, environment: environment)
            choice = runtime.choice
            let (skipped, idle) = try await background {
                let skipped = try AssistantGuide.install(paths)
                let live = Set(try runtime.agents().filter(\.value.isLive).keys)
                try runtime.begin()
                try store.recover(live: live)
                try store.ensureResident(agent: agent)
                // 作業は数が多くなるので、止まっていたら、オーナーが再開するまで動かさない。
                return (skipped, try store.tabs().filter { $0.kind == .work && $0.hasConversation && !live.contains($0.id) })
            }
            for tab in idle { stopped[tab.id] = "AIは止まっています" }
            self.runtime = runtime
            terminalTool = runtime.terminal
            unavailable = nil
            if !skipped.isEmpty {
                let names = skipped.joined(separator: "、")
                reportError(ToddError(.failed, "AI向けの指示を置けませんでした。同じ名前のファイルがあります: \(names)"))
            }
            // 続く同期の中で、端末のツールを切り替えてつなぎ直すことがある。
            isConnecting = false
            await sync()
        } catch {
            unavailable = (error as? ToddError)?.message ?? error.localizedDescription
            claim = nil
        }
    }

    private func disconnect() {
        changes += 1
        runtime = nil
        terminalTool = nil
        (agents, stopped, slowToStart, nextArrange, lastFailure) = ([:], [:], [], .distantPast, nil)
        attention = AttentionTracker()
        for terminal in terminals.values { terminal.close() }
        terminals = [:]
    }

    /// 画面から切り離す。AIはプラグインの端末で動き続ける。
    func stop() {
        timer?.invalidate()
        timer = nil
        environment = nil
        disconnect()
        claim = nil
    }

    // MARK: 記録との同期

    /// 重なった要求はまとめ、最後の要求より後の記録を必ず読む。
    func sync() async {
        guard environment?.isEmpty == false, !isConnecting || runtime != nil else { return }
        await checkTerminal()
        guard runtime != nil else { return }
        needsSync = true
        if let syncing { return await syncing.value }
        let task = Task { @MainActor in
            while needsSync {
                needsSync = false
                do {
                    try await reconcile()
                    lastFailure = nil
                } catch {
                    // 短い間隔で繰り返すので、同じ失敗は1度だけ知らせる。
                    let message = (error as? ToddError)?.message ?? error.localizedDescription
                    if runtime != nil, message != lastFailure { reportError(error) }
                    lastFailure = message
                }
            }
            syncing = nil
        }
        syncing = task
        await task.value
    }

    /// 端末のツールが、CLIや、ほかのMacから同期された設定で変わったことに気付く。
    private func checkTerminal() async {
        let selection = TerminalSelection(tasks: tasks)
        guard !isSwitching, let choice,
              let (current, configured) = try? await background({ (try selection.current(), try selection.configured()) }),
              choice == self.choice, !isSwitching else { return }
        guard current == choice else { return await reconnect() }
        if needsReconnect, launching.isEmpty {
            needsReconnect = false
            return await reconnect()
        }
        let pending = configured == choice ? nil : configured
        if pending != pendingTerminal { pendingTerminal = pending }
        if let following = switchRequest?.following, following != pending { switchRequest = nil }
        guard let pending else { return declined = nil }
        if switchRequest == nil { await follow(pending) }
    }

    /// 取り込みや削除のあとに、端末のプラグインを読み直す。使用中のものが変わったら、次の同期でつなぎ直す。AIは止めない。
    func reloadPlugins() async {
        needsPlugins = true
        if let reloadingPlugins { return await reloadingPlugins.value }
        let paths = paths
        let task = Task { @MainActor in
            while needsPlugins {
                needsPlugins = false
                if let plugins = try? await background({ PluginCatalog(paths: paths).terminals }) { await update(plugins) }
            }
            reloadingPlugins = nil
        }
        reloadingPlugins = task
        await task.value
    }

    private func update(_ plugins: [Plugin]) async {
        guard plugins != terminalPlugins else { return }
        func used(_ plugins: [Plugin]) -> Plugin? { plugins.first { $0.id == choice?.plugin } }
        if let plugin = used(plugins), plugin != used(terminalPlugins) { needsReconnect = true }
        terminalPlugins = plugins
        await sync()
    }

    private func reconnect() async {
        (pendingTerminal, declined) = (nil, nil)
        if switchRequest?.following != nil { switchRequest = nil }
        disconnect()
        await connect()
    }

    /// `config.yaml` に合わせて切り替える。動いているAIがあれば、止めてよいかを確かめる。
    private func follow(_ next: TerminalSelection.Choice) async {
        guard let environment, launching.isEmpty else { return }
        let runtime = ChatRuntime(tasks: tasks, chats: store, cli: cli, environment: environment), changes = changes
        let running = try? await background { try runtime.runningNames() }
        // 問い合わせている間にAIを起動していたら、次の同期で調べ直す。
        guard switchRequest == nil, pendingTerminal == next, launching.isEmpty, changes == self.changes else { return }
        let request = request(next.plugin, following: next, running: running, isFromSettings: isSettingsActive())
        // 同期は重なって動くので、問い合わせている間に見送られていないかを、ここで確かめる。
        if running == [] { await perform(request) } else if next != declined { switchRequest = request }
    }

    private func request(_ id: String, following: TerminalSelection.Choice?, running: [String]?, isFromSettings: Bool) -> SwitchRequest {
        let plugin = terminalPlugins.first { $0.id == id }
        return SwitchRequest(
            following: following, plugin: id, name: plugin?.name ?? Plugin.visible(id), isMissing: plugin == nil, running: running, isFromSettings: isFromSettings
        )
    }

    private func perform(_ request: SwitchRequest) async {
        guard let environment, !isSwitching else { return }
        isSwitching = true
        let runtime = ChatRuntime(tasks: tasks, chats: store, cli: cli, environment: environment)
        do {
            try await background {
                try runtime.switchTerminal(to: request.following == nil ? request.plugin : nil, force: request.running == nil)
            }
        } catch {
            // 同じ失敗を繰り返さないように、設定画面からやり直すまで尋ねない。
            declined = request.following
            isSwitching = false
            return reportError(error)
        }
        // 古いプラグインでAIを起動し直さないように、すぐにつなぎ直す。
        isSwitching = false
        await reconnect()
    }

    private func reconcile() async throws {
        guard let runtime else { return }
        let store = store, changes = changes
        var (current, agents, workspaces, sessions) = try await background {
            let agents = try runtime.refresh()
            return (try store.tabs(), agents, try runtime.workspaces.all(), try store.sessions())
        }
        guard self.runtime != nil else { return }
        guard changes == self.changes else { return needsSync = true }
        for tab in current where tab.wantsClose && !isBeingRead(tab) && !launching.contains(tab.id) {
            detach(tab.id)
            stopped[tab.id] = nil
            agents[tab.id] = nil
            try await background { try runtime.close(tab) }
            current.removeAll { $0.id == tab.id }
        }
        guard self.runtime != nil else { return }
        // 場所の特定が終わったGrillと、読む場所が増えたGrillは、端末を切って、同じタブで起動し直す。
        for index in current.indices where current[index].wantsRestart && !current[index].wantsClose && !launching.contains(current[index].id) {
            let tab = current[index], id = tab.id
            detach(id)
            (stopped[id], agents[id], self.agents[id]) = (nil, nil, nil)
            guard let next = try await background({ try runtime.restart(tab); return try store.tab(id) }) else { continue }
            current[index] = next
        }
        guard self.runtime != nil else { return }
        for tab in current where !tab.wantsClose && !launching.contains(tab.id) {
            if let agent = agents[tab.id], agent.isLive {
                stopped[tab.id] = nil
            } else if let agent = agents[tab.id] {
                agents[tab.id] = nil
                try await background { try runtime.terminate(tab.id) }
                ended(tab.id, "AIが終了しました(\(agent.exitCode.map { "終了コード \($0)" } ?? "強制終了"))")
                if tab.kind != .work, !tab.isFinished, agent.hasCrashed, attention.isReady { alert(tab, .failed) }
            } else if stopped[tab.id] == nil {
                if self.agents[tab.id] != nil {
                    ended(tab.id, "AIの端末がなくなりました")
                } else if tab.hasFailed {
                    // 前回の終了で止まった作成は、オーナーがやり直すまで動かさない。
                    stopped[tab.id] = "作成が途中で止まりました"
                } else {
                    launch(tab)
                }
            }
        }
        // 問い合わせの間に起動し終えたAIを、消さないようにする。
        for (id, agent) in self.agents where launching.contains(id) { agents[id] = agent }
        if agents != self.agents { self.agents = agents }
        if workspaces != self.workspaces { self.workspaces = workspaces }
        if current != tabs { tabs = current }
        announce(current, agents)
        let gone = sessions.filter { $0.isOver }
        if !gone.isEmpty {
            try await background { try runtime.forget(gone) }
            sessions.removeAll { $0.isOver }
        }
        if sessions != self.sessions { self.sessions = sessions }
        if let requested = current.last(where: { $0.wantsFocus && $0.kind != .work }) { selection = requested.id }
        // 作業は、AIが動き出してから外のアプリで開く。始められなかったら、理由を詳細に出すだけにする。
        for tab in current where tab.wantsFocus && (tab.kind != .work || agents[tab.id] != nil || stopped[tab.id] != nil) {
            try await background { try store.clearFocusRequest(tab.id) }
            if tab.kind == .work, agents[tab.id] != nil, openLabel != nil { openOutside(tab.id) }
        }
        if !chats.contains(where: { $0.id == selection }) { selection = chats.first?.id }
        attachSelected()
        deliver(runtime)
        await arrange(runtime)
    }

    /// PRのマージや成果物の確認を、作業のAIに伝える。PRは約1分おきに調べる。
    /// 端末に書きかけの文があると送るまで待たされるので、ほかの同期を止めないように別に動かす。
    private func deliver(_ runtime: ChatRuntime) {
        guard !isDelivering, !isSwitching, Date() >= nextDelivery else { return }
        isDelivering = true
        let agents = agents, checksPulls = Date() >= nextPullCheck
        if checksPulls { nextPullCheck = Date(timeIntervalSinceNow: 60) }
        Task {
            do {
                if checksPulls { try await background { try runtime.checkPullRequests(agents) } }
                // 調べている間に状態が変わったAIに送らないように、いまの状態を使う。
                if self.runtime != nil, !isSwitching {
                    let agents = self.agents
                    try await background { try runtime.sendEvents(agents) }
                }
                deliveryFailure = nil
            } catch {
                // 送れなかったものは、間を置いて送り直す。同じ失敗は1度だけ知らせる。
                nextDelivery = Date(timeIntervalSinceNow: 60)
                let message = (error as? ToddError)?.message ?? error.localizedDescription
                if self.runtime != nil, message != deliveryFailure { reportError(error) }
                deliveryFailure = message
            }
            isDelivering = false
        }
    }

    /// 作業のAIは外のアプリで見るので、チャットだけを知らせる。
    private func announce(_ tabs: [ChatTab], _ agents: [String: RunningAgent]) {
        let chats = tabs.filter { $0.kind != .work && !$0.wantsClose }
        let observations = chats.compactMap { tab in
            agents[tab.id].map { AttentionTracker.Observation(tab, $0, isStuck: isWaitingToStart(tab)) }
        }
        for (id, attention) in attention.update(observations) {
            if let tab = chats.first(where: { $0.id == id }) { alert(tab, attention) }
        }
    }

    private func alert(_ tab: ChatTab, _ attention: Attention) {
        guard !isInFront() || tab.id != selection else { return }
        notify(ChatAlert(tab, attention))
    }

    /// 外のアプリが後から起動されることもあるので、変わらなくても、間を置いて並べ直す。表示の補助なので、失敗は知らせない。
    private func arrange(_ runtime: ChatRuntime) async {
        let agents = agents, terminals = agents.mapValues(\.id)
        guard !agents.isEmpty, Date() >= nextArrange || terminals != arranged else { return }
        arranged = terminals
        let succeeded = (try? await background { try runtime.arrange(agents) }) ?? false
        nextArrange = Date(timeIntervalSinceNow: succeeded ? 5 : 30)
    }

    /// 書き終えた作成のタブは、見ている間は閉じない。
    private func isBeingRead(_ tab: ChatTab) -> Bool {
        tab.kind == .draft && tab.isFinished && tab.id == selection
    }

    private func launch(_ tab: ChatTab) {
        guard let runtime, !isSwitching, launching.insert(tab.id).inserted else { return }
        stopped[tab.id] = nil
        let size = lastSize
        Task {
            do {
                let agent = try await background { try runtime.launch(tab, size: size) }
                agents[tab.id] = agent
                attention.forget(tab.id)
                if let notice = agent.notice { reportError(ToddError(.failed, notice)) }
                watchStartup(tab.id, agent.id)
            } catch {
                ended(tab.id, (error as? ToddError)?.message ?? error.localizedDescription)
            }
            launching.remove(tab.id)
            changes += 1
            await sync()
        }
    }

    /// 選んだタブの端末を画面につなぐ。
    private func attachSelected() {
        guard let id = selection, terminals[id] == nil, selectedTab?.kind != .work, let agent = agents[id], agent.isLive,
              let runtime, let executable = agent.attach.first else { return }
        terminals[id] = ChatTerminal(
            executable: executable, arguments: Array(agent.attach.dropFirst()), environment: runtime.environment, folder: paths.dataRoot,
            openLink: { [weak self] in self?.openLink($0) },
            reference: { [weak self] in self?.dropReference($0) },
            typed: { [weak self] in self?.typed(id) },
            resized: { [weak self] in self?.lastSize = $0 },
            // 接続が切れただけなら、次の問い合わせでつなぎ直す。AIが終わったかどうかも、そこで分かる。
            ended: { [weak self] in self?.detach(id) }
        )
    }

    /// 端末に落とされたものを、AIに伝える文字列にする。
    func dropReference(_ pasteboard: NSPasteboard) -> String? {
        pasteboard.string(forType: .toddTimeline).flatMap(timelineReference)
            ?? pasteboard.string(forType: .toddTask).flatMap(taskReference)
    }

    private func detach(_ id: String) { terminals.removeValue(forKey: id)?.close() }

    /// AIはフォルダを信頼するかなどを起動直後に尋ねる。このときhookは届かないので、時間で判断する。
    private func watchStartup(_ id: String, _ terminal: String) {
        slowToStart.remove(id)
        Task { [startupLimit] in
            try? await Task.sleep(for: startupLimit)
            if agents[id]?.id == terminal { slowToStart.insert(id) }
        }
    }

    private func ended(_ id: String, _ reason: String) {
        stopped[id] = reason
        detach(id)
        update { try $0.processEnded(id) }
    }

    private func typed(_ id: String) {
        guard tabs.first(where: { $0.id == id })?.needsPermission == true else { return }
        update { try $0.permissionAnswered(id) }
    }

    // MARK: 操作

    func terminal(_ id: String) -> ChatTerminal? { terminals[id] }

    func select(_ id: String) {
        guard id != selection else { return }
        selection = id
        attachSelected()
        // 読み終えた作成のタブを閉じる。
        Task { await sync() }
    }

    func open(agent: ChatAgent) { update { try $0.open(agent: agent) } }
    func close(_ id: String) {
        // 書き終えた作成のタブは、見ている間は残す。閉じる操作をしたら、見終えたものとして扱う。
        if id == selection { selection = chats.first?.id }
        update { try $0.requestClose(id) }
    }

    func startGrill(_ task: String, agent: ChatAgent, model: String? = nil, effort: String? = nil, request: String? = nil) {
        update { try $0.startGrill(task, agent: agent, model: model, effort: effort, request: request) }
    }

    func startDraft(_ task: String, agent: ChatAgent, model: String? = nil, effort: String? = nil, request: String? = nil) {
        update { try $0.startDraft(task, agent: agent, model: model, effort: effort, request: request) }
    }

    func startPluginChat(_ task: String, plugin: String, request: String, agent: ChatAgent) {
        update { try $0.startPluginChat(task, plugin: plugin, request: request, agent: agent) }
    }

    /// 専用の作業場でAIに作業させる。
    func startWork(_ task: String, repository: String? = nil, agent: ChatAgent, model: String?, effort: String?) {
        let stuck = workTab(of: task, repository: repository).flatMap { stopped[$0.id] == nil ? nil : $0.id }
        Task {
            await attempt { try $0.startWork(task, repository: repository, agent: agent, model: model, effort: effort) }
            if let stuck { reset(stuck, agent: agent, options: (model, effort)) } else { await sync() }
        }
    }

    /// 外のアプリで、タブの端末を開く。
    func openOutside(_ id: String) {
        guard let runtime else { return }
        let session = sessions.first { $0.id == id }
        Task {
            do {
                try await background { if let session { try runtime.open(session) } else { try runtime.open(id) } }
            } catch {
                reportError(error)
            }
        }
    }

    /// 端末のツールを切り替える。動いているAIがあれば、一覧を示して確かめる。
    func requestSwitch(to id: String, fromSettings: Bool = false) {
        guard let environment, !isSwitching else { return }
        let runtime = ChatRuntime(tasks: tasks, chats: store, cli: cli, environment: environment), tasks = tasks
        Task {
            // 使用中のものに戻すだけなら、AIを止めなくてよい。
            if id == choice?.plugin, id != pendingTerminal?.plugin {
                do { try await background { try tasks.updateConfiguration { $0.terminal = id } } } catch { reportError(error) }
                return await sync()
            }
            let running = try? await background { try runtime.runningNames() }
            let request = request(id, following: nil, running: running, isFromSettings: fromSettings)
            guard running == [] else { return switchRequest = request }
            await perform(request)
        }
    }

    func confirmSwitch(_ request: SwitchRequest) { Task { await perform(request) } }

    /// 確認を閉じる。同期で伝わった変更は、設定画面から切り替えるか、AIがいなくなるまで待たせる。
    func dismissSwitch() {
        if let following = switchRequest?.following { declined = following }
        switchRequest = nil
    }

    func clean(_ task: String) {
        guard let runtime, cleaning.insert(task).inserted else { return }
        Task {
            do { try await background { try runtime.clean(task) } } catch { reportError(error) }
            cleaning.remove(task)
            await sync()
        }
    }

    // MARK: 完了

    private func isolatedRuntime() throws -> ChatRuntime {
        guard let environment, !environment.isEmpty else { throw ToddError(.failed, "このMacの環境を読み込めていません") }
        return ChatRuntime(tasks: tasks, chats: store, cli: cli, environment: environment)
    }

    /// PRの状態を調べる。端末のツールが使えなくても調べられる。
    func checkPullRequest(_ url: String) async throws -> PullRequest {
        let runtime = try isolatedRuntime()
        return try await background { try runtime.checkPullRequest(url) }
    }

    func checkCleanup(_ task: String) async -> CleanupCheck {
        guard let runtime else { return .refused("チャットを使えないため、AIの終了と片付けはできません") }
        return (try? await background { runtime.checkCleanup(task) }) ?? .nothing
    }

    /// 作業のAIを終了し、作業場を片付けて、タスクを完了にする。チャットを使えなければ、完了にするだけにする。
    func complete(_ task: String, includingSubtasks: Bool, cleaning isCleaning: Bool, plugins: [String] = []) async -> CompletionResult {
        guard let runtime else {
            // 端末のツールが使えなくても、プラグインの操作はできる。
            if !plugins.isEmpty {
                return (try? await background { [tasks, environment] in
                    ChatRuntime.completeWithoutAgents(task, includingSubtasks: includingSubtasks, plugins: plugins, tasks: tasks, environment: environment ?? [:])
                }) ?? CompletionResult()
            }
            let tasks = tasks
            do {
                return try await background {
                    _ = try tasks.complete(task, includingSubtasks: includingSubtasks)
                    return .completed
                }
            } catch {
                return CompletionResult(failure: (error as? ToddError)?.message ?? error.localizedDescription)
            }
        }
        // 起動の途中のAIは、止めたあとで動き出してしまう。
        guard !tabs.contains(where: { $0.kind == .work && $0.task == task && launching.contains($0.id) }) else {
            return CompletionResult(failure: "AIを起動しています。起動してからやり直してください")
        }
        guard cleaning.insert(task).inserted else { return CompletionResult(failure: "作業場を片付けています") }
        let result = (try? await background { runtime.complete(task, includingSubtasks: includingSubtasks, cleaning: isCleaning, plugins: plugins) }) ?? CompletionResult()
        cleaning.remove(task)
        changes += 1
        await sync()
        return result
    }

    /// ゴミ箱のタスクを、作業場を片付けてから完全に消す。端末のプラグインが使えなくても、作業場のないタスクは消せる。
    func purge(_ items: [TaskItem]) async -> PurgeReport? {
        guard let environment, !items.isEmpty else { return nil }
        let runtime = ChatRuntime(tasks: tasks, chats: store, cli: cli, environment: environment)
        // 自動と手動の削除が、同じworktreeを同時に片付けないようにする。
        let previous = purging
        let task = Task { () -> PurgeReport? in
            _ = await previous?.value
            return try? await background { runtime.purgeEach(items) }
        }
        purging = task
        let report = await task.value
        await sync()
        return report
    }

    /// 止まったAIを、前回の会話の続きから動かす。
    func resume(_ id: String) {
        guard stopped[id] != nil, let tab = tabs.first(where: { $0.id == id }) else { return }
        launch(tab)
    }

    /// 会話を最初からやり直す。
    func reset(_ id: String, agent: ChatAgent, options: (model: String?, effort: String?)? = nil) {
        guard let runtime, launching.insert(id).inserted else { return }
        let store = store
        detach(id)
        Task {
            do {
                try await background {
                    try runtime.terminate(id)
                    try store.reset(id, agent: agent, options: options)
                }
                agents[id] = nil
                stopped[id] = nil
            } catch {
                reportError(error)
            }
            launching.remove(id)
            changes += 1
            await sync()
        }
    }

    // MARK: 表示

    /// このMacで使える端末のプラグイン
    private(set) var terminalPlugins: [Plugin]
    /// このMacで使用中のプラグイン
    var terminalPlugin: String? { choice?.plugin }

    /// 画面に端末を出すタブ。作業は含めない。
    var chats: [ChatTab] { tabs.filter { $0.kind != .work } }

    var selectedTab: ChatTab? { tabs.first { $0.id == selection } }

    /// オーナーの答えを待っているか
    func isBlocked(_ tab: ChatTab) -> Bool { agents[tab.id]?.state == .blocked }

    /// 起動時の確認に、オーナーの答えが必要そうか。状態を伝えないAIでは、時間で判断する。
    func isWaitingToStart(_ tab: ChatTab) -> Bool {
        !tab.hasStarted && agents[tab.id].map { $0.state == nil } == true && slowToStart.contains(tab.id)
    }

    func workTab(of task: String) -> ChatTab? { tabs.last { $0.kind == .work && $0.task == task && !$0.wantsClose } }

    /// 決まった作業場のタブ。リポジトリを使わないフォルダなら、`repository` は `nil`。
    func workTab(of task: String, repository: String?) -> ChatTab? {
        tabs.last { $0.kind == .work && $0.task == task && $0.repository == repository && !$0.wantsClose }
    }

    func sessions(of task: String, repository: String?) -> [AgentSession] { sessions.filter { $0.task == task && $0.repository == repository } }

    /// このMacで作業のAIが動いているタスク。オーナーが自分で開いたAIも含む。
    var workingTasks: Set<String> {
        Set(tabs.filter { $0.kind == .work && agents[$0.id]?.state == .working }.compactMap(\.task)
            + sessions.filter { $0.state == .working }.map(\.task))
    }

    var draftStates: [String: DraftState] {
        var states: [String: DraftState] = [:]
        for tab in tabs where tab.kind == .draft && !tab.isFinished && !tab.wantsClose {
            if let task = tab.task { states[task] = tab.hasFailed ? .failed : .running }
        }
        return states
    }

    func draftTab(of task: String) -> ChatTab? {
        tabs.last { $0.kind == .draft && $0.task == task && !$0.wantsClose }
    }

    // MARK: 内部の処理

    private func update(_ work: @escaping @Sendable (ChatStore) throws -> Void) {
        Task {
            await attempt(work)
            await sync()
        }
    }

    private func attempt(_ work: @escaping @Sendable (ChatStore) throws -> Void) async {
        let store = store
        do { try await background { try work(store) } } catch { reportError(error) }
    }

    /// プラグインやGitの応答を待つので、画面とSwiftの並行処理のスレッドを塞がないように、別のスレッドで動かす。
    private func background<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
        }
    }
}
