import AppKit
import Observation
import ToddCore

/// チャットのタブと、そこで動くAIを管理する。
///
/// タブの記録はDBにあり、CLIとAIのhookも書き換える。ここではその記録に合わせて、端末を起動し、止める。
@MainActor
@Observable
final class ChatController {
    /// ツリーと詳細に示す、AIによる作成の状態
    enum DraftState: Equatable { case running, failed }

    private(set) var tabs: [ChatTab] = []
    private(set) var selection: String?
    /// AIが動いていないタブと、その理由
    private(set) var stopped: [String: String] = [:]
    /// 起動してしばらくたっても、入力を受け付けていないタブ
    private(set) var slowToStart: Set<String> = []
    /// チャットを使えない理由
    private(set) var unavailable: String?

    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored var timelineReference: (String) -> String? = { _ in nil }

    @ObservationIgnored private let paths: ToddPaths
    @ObservationIgnored private let service: ChatService
    @ObservationIgnored private let cli: String
    @ObservationIgnored private let startupLimit: Duration
    @ObservationIgnored private let loadEnvironment: @Sendable () async -> [String: String]
    @ObservationIgnored private var claim: AppClaim?
    @ObservationIgnored private var environment: [String: String] = [:]
    @ObservationIgnored private var terminals: [String: ChatTerminal] = [:]
    @ObservationIgnored private var syncing: Task<Void, Never>?
    @ObservationIgnored private var needsSync = false

    init(
        paths: ToddPaths, cli: String = ChatController.bundledCLI, startupLimit: Duration = .seconds(10),
        loadEnvironment: @escaping @Sendable () async -> [String: String] = { await AgentEnvironment.shared.value }
    ) throws {
        self.paths = paths
        self.cli = cli
        self.startupLimit = startupLimit
        self.loadEnvironment = loadEnvironment
        service = ChatService(store: try ChatStore(paths: paths))
    }

    /// アプリに同梱した `todd`。`swift run` で起動したときは、同じフォルダにあるものを使う。
    static var bundledCLI: String {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/todd")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled.path }
        return (Bundle.main.executableURL ?? bundled).deletingLastPathComponent().appending(path: "todd").path
    }

    func start(agent: ChatAgent) async {
        do {
            guard let claim = try await service.perform({ try $0.claimApp() }) else {
                unavailable = "別のTODDがチャットを使っています"
                return
            }
            self.claim = claim
            let paths = paths
            let skipped = try await service.perform { store in
                let skipped = try AssistantGuide.install(paths)
                try store.recover()
                try store.ensureResident(agent: agent)
                return skipped
            }
            if !skipped.isEmpty {
                let names = skipped.joined(separator: "、")
                reportError(ToddError(.failed, "AI向けの指示を置けませんでした。同じ名前のファイルがあります: \(names)"))
            }
            environment = await loadEnvironment()
            await sync()
        } catch {
            unavailable = "チャットを始められません"
            reportError(error)
        }
    }

    func stop() {
        for terminal in terminals.values { terminal.close() }
        terminals = [:]
        claim = nil
    }

    // MARK: 記録との同期

    /// 重なった要求はまとめ、最後の要求より後の記録を必ず読む。
    func sync() async {
        guard claim != nil, !environment.isEmpty else { return }
        needsSync = true
        if let syncing { return await syncing.value }
        let task = Task { @MainActor in
            while needsSync {
                needsSync = false
                do { try await reconcile() } catch { reportError(error) }
            }
            syncing = nil
        }
        syncing = task
        await task.value
    }

    private func reconcile() async throws {
        var current = try await service.perform { try $0.tabs() }
        guard claim != nil else { return }
        for tab in current where tab.wantsClose && !isBeingRead(tab) {
            terminals.removeValue(forKey: tab.id)?.close()
            stopped[tab.id] = nil
            try await service.perform { try $0.remove(tab.id) }
            current.removeAll { $0.id == tab.id }
        }
        for tab in current where terminals[tab.id] == nil && stopped[tab.id] == nil && !tab.wantsClose {
            // 前回の終了で止まった作成は、オーナーがやり直すまで動かさない。
            if tab.hasFailed { stopped[tab.id] = "作成が途中で止まりました" } else { launch(tab) }
        }
        if current != tabs { tabs = current }
        if let requested = current.last(where: \.wantsFocus) { selection = requested.id }
        for tab in current where tab.wantsFocus { try await service.perform { try $0.clearFocusRequest(tab.id) } }
        if !current.contains(where: { $0.id == selection }) { selection = current.first?.id }
    }

    /// 書き終えた作成のタブは、見ている間は閉じない。
    private func isBeingRead(_ tab: ChatTab) -> Bool {
        tab.kind == .draft && tab.isFinished && tab.id == selection
    }

    private func launch(_ tab: ChatTab) {
        guard let executable = AgentEnvironment.locate(tab.agent.rawValue, in: environment) else {
            ended(tab.id, "\(tab.agent.rawValue) コマンドが見つかりません")
            return
        }
        // Codexは、信頼したフォルダの .codex に書かれたコマンドを実行する。TODDは置かないので、あれば止める。
        if tab.agent == .codex, FileManager.default.fileExists(atPath: paths.dataRoot.appending(path: ".codex").path) {
            ended(tab.id, "データのフォルダに .codex があります。中のコマンドが実行されるおそれがあるため、起動しません")
            return
        }
        stopped[tab.id] = nil
        let id = tab.id
        terminals[id] = ChatTerminal(
            executable: executable, arguments: AgentCommand(tab, cli: cli, paths: paths).arguments,
            environment: AgentEnvironment.environment(for: tab, base: environment, cli: cli, paths: paths),
            folder: paths.dataRoot,
            openLink: { [weak self] in self?.openLink($0) },
            reference: { [weak self] in self?.timelineReference($0) },
            typed: { [weak self] in self?.typed(id) },
            ended: { [weak self] code in
                self?.ended(id, code == 0 ? "AIが終了しました" : "AIが終了しました(\(code.map { "終了コード \($0)" } ?? "強制終了"))")
            }
        )
        watchStartup(id)
    }

    /// AIはフォルダを信頼するかなどを起動直後に尋ねる。このときhookは届かないので、時間で判断する。
    private func watchStartup(_ id: String) {
        slowToStart.remove(id)
        let terminal = terminals[id]
        Task { [startupLimit] in
            try? await Task.sleep(for: startupLimit)
            if terminals[id] === terminal, terminal != nil { slowToStart.insert(id) }
        }
    }

    private func ended(_ id: String, _ reason: String) {
        stopped[id] = reason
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
        // 読み終えた作成のタブを閉じる。
        Task { await sync() }
    }

    func open(agent: ChatAgent) { update { try $0.open(agent: agent) } }
    func close(_ id: String) { update { try $0.requestClose(id) } }

    func startGrill(_ task: String, agent: ChatAgent, request: String? = nil) {
        update { try $0.startGrill(task, agent: agent, request: request) }
    }

    func startDraft(_ task: String, agent: ChatAgent, request: String? = nil) {
        update { try $0.startDraft(task, agent: agent, request: request) }
    }

    /// 止まったAIを、前回の会話の続きから動かす。
    func resume(_ id: String) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        restart(id) { launch(tab) }
    }

    /// 会話を最初からやり直す。
    func reset(_ id: String, agent: ChatAgent) {
        Task {
            await attempt { try $0.reset(id, agent: agent) }
            restart(id) {}
            await sync()
        }
    }

    private func restart(_ id: String, _ launch: () -> Void) {
        terminals.removeValue(forKey: id)?.close()
        stopped[id] = nil
        launch()
        // 端末は監視の対象外なので、タブの一覧を入れ直して表示を更新する。
        tabs = tabs.map { $0 }
    }

    // MARK: 表示

    var selectedTab: ChatTab? { tabs.first { $0.id == selection } }

    /// 起動時の確認に、オーナーの答えが必要そうか
    func isWaitingToStart(_ tab: ChatTab) -> Bool {
        !tab.hasStarted && stopped[tab.id] == nil && slowToStart.contains(tab.id)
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
        do { try await service.perform(work) } catch { reportError(error) }
    }
}

/// DBの読み書きを、画面を止めないように順番に行う。
private actor ChatService {
    private let store: ChatStore

    init(store: ChatStore) {
        self.store = store
    }

    func perform<Value: Sendable>(_ work: @Sendable (ChatStore) throws -> Value) throws -> Value {
        try work(store)
    }
}
