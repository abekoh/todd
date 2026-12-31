import Foundation
import Observation
import ToddCore

/// ほかのMacとの記録の同期を、変更に合わせて自動で行う。
@MainActor
@Observable
final class SyncController {
    private(set) var replicas: [StateSync.Replica] = []
    private(set) var isSyncing = false
    /// 最後の同期に失敗した理由
    private(set) var error: String?

    @ObservationIgnored private let paths: ToddPaths
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private var sync: StateSync?
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var needsRun = false
    @ObservationIgnored private var timer: Timer?

    /// 書き出しは、クラウドへの送信を減らすために、変更が落ち着くまで待つ。
    init(paths: ToddPaths, delay: Duration = .seconds(30)) {
        (self.paths, self.delay) = (paths, delay)
    }

    func start() async {
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.run() } }
        }
        await run()
    }

    /// 最後の変更を書き出して終える。クラウドの応答が遅くても、アプリの終了を長く待たせない。
    func stop(limit: Duration = .seconds(3)) async {
        guard timer != nil else { return }
        scheduled?.cancel()
        timer?.invalidate()
        timer = nil
        var isFinished = false
        Task {
            await running?.value
            await perform { try $0.export() }
            isFinished = true
        }
        let deadline = ContinuousClock.now + limit
        while !isFinished, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// このMacの記録が変わったときに呼ぶ。
    func recordsChanged() { schedule(delay) }

    /// 同期フォルダが変わったときに呼ぶ。ほかのMacの複製が届いたかもしれない。
    func folderChanged() {
        guard scheduled == nil else { return }
        schedule(min(delay, .seconds(2)))
    }

    private func schedule(_ delay: Duration) {
        guard timer != nil else { return }
        scheduled?.cancel()
        scheduled = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            scheduled = nil
            await run()
        }
    }

    /// 重なった要求はまとめ、最後の要求より後の記録を必ず同期する。
    func run() async {
        needsRun = true
        if let running { return await running.value }
        let task = Task { @MainActor in
            isSyncing = true
            while needsRun {
                needsRun = false
                await perform { try $0.run() }
            }
            isSyncing = false
            running = nil
        }
        running = task
        await task.value
    }

    private func perform(_ work: @escaping @Sendable (StateSync) throws -> Void) async {
        let paths = paths, current = sync
        // 実体がクラウドにしかない複製は読み込みに時間がかかるので、別のスレッドで動かす。
        let result: Result<(StateSync, [StateSync.Replica]), any Error> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Result {
                    let sync = try current ?? StateSync(paths: paths)
                    try work(sync)
                    return (sync, try sync.replicas())
                })
            }
        }
        switch result {
        case .success(let (sync, replicas)):
            (self.sync, error) = (sync, nil)
            if replicas != self.replicas { self.replicas = replicas }
        case .failure(let failure):
            error = (failure as? ToddError)?.message ?? failure.localizedDescription
        }
    }
}
