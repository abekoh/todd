import Foundation
import Observation
import ToddCore

/// herdrの作業場の操作と、待ち状態の定期的な判定。
@MainActor
@Observable
final class WorkspaceController {
    enum Work { case starting, opening, cleaning }

    /// タスクのIDごとの、このMacの作業場
    private(set) var workspaces: [String: Workspace] = [:]
    /// 時間のかかる操作をしているタスク
    private(set) var working: [String: Work] = [:]

    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }
    @ObservationIgnored private let store: WorkspaceStore
    @ObservationIgnored private let cli: String
    @ObservationIgnored private let interval: TimeInterval
    @ObservationIgnored private let loadEnvironment: @Sendable () async -> [String: String]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var isChecking = false

    /// 問い合わせは十数ミリ秒で終わるので、イベントを購読せずに繰り返す。
    init(
        tasks: TaskStore, cli: String = ChatController.bundledCLI, interval: TimeInterval = 3,
        loadEnvironment: @escaping @Sendable () async -> [String: String] = { await AgentEnvironment.shared.value }
    ) throws {
        store = try WorkspaceStore(tasks: tasks)
        self.cli = cli
        self.interval = interval
        self.loadEnvironment = loadEnvironment
    }

    func start() async {
        await reload()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            // 定期的な失敗のたびに警告を出さない。再チェックのボタンでは理由を示す。
            MainActor.assumeIsolated { _ = Task { try? await self?.check() } }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func reload() async {
        do {
            let all = try await perform { store, _ in try store.all() }
            let next = Dictionary(uniqueKeysWithValues: all.map { ($0.task, $0) })
            if next != workspaces { workspaces = next }
        } catch {
            reportError(error)
        }
    }

    /// 待ち状態を判定し直す。書き換えた結果は、ファイルの監視を通じて画面に届く。
    func check() async throws {
        guard !workspaces.isEmpty, !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        try await perform { store, environment in _ = try store.refresh(environment: environment) }
    }

    func start(_ task: String, agent: ChatAgent) {
        let cli = cli
        run(task, .starting) { try $0.start(task, agent: agent, cli: cli, environment: $1) }
    }

    func open(_ task: String) { run(task, .opening) { try $0.open(task, environment: $1) } }
    func clean(_ task: String) { run(task, .cleaning) { try $0.clean(task, environment: $1) } }

    private func run(_ task: String, _ work: Work, _ body: @escaping @Sendable (WorkspaceStore, [String: String]) throws -> Void) {
        guard working[task] == nil else { return }
        working[task] = work
        Task {
            do {
                try await perform(body)
            } catch {
                reportError(error)
            }
            working[task] = nil
            await reload()
        }
    }

    /// herdrの応答を待つので、Swiftの並行処理のスレッドを塞がないように別のスレッドで動かす。
    private func perform<Value: Sendable>(
        _ work: @escaping @Sendable (WorkspaceStore, [String: String]) throws -> Value
    ) async throws -> Value {
        let store = store, environment = await loadEnvironment()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work(store, environment) })
            }
        }
    }
}
