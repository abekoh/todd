import Foundation
import Observation
import ToddCore

/// リポジトリの索引の表示と更新。
@MainActor
@Observable
final class RepositoryController {
    struct Item: Identifiable, Equatable {
        let entry: RepositoryEntry
        /// このMacのghqにあるか
        let isLocal: Bool
        var id: String { entry.repository }
    }

    private(set) var items: [Item] = []
    /// 一覧を1度でも読めたか
    private(set) var isLoaded = false
    private(set) var isUpdating = false
    private(set) var progress: (done: Int, total: Int)?
    /// 取得しているリポジトリ
    private(set) var cloning: Set<String> = []
    /// 最後の更新の結果
    private(set) var message: String?
    /// 一覧を読めない理由
    private(set) var error: String?

    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }
    @ObservationIgnored private let paths: ToddPaths
    @ObservationIgnored private let loadEnvironment: @Sendable () async -> [String: String]

    init(paths: ToddPaths, loadEnvironment: @escaping @Sendable () async -> [String: String] = { await AgentEnvironment.shared.value }) {
        self.paths = paths
        self.loadEnvironment = loadEnvironment
    }

    var file: URL { paths.repositories }
    func isLocal(_ repository: String) -> Bool { items.contains { $0.id == repository && $0.isLocal } }
    func entry(_ repository: String) -> RepositoryEntry? { items.first { $0.id == repository }?.entry }
    func url(of repository: String) -> String { GhqRepositories.url(of: repository, origin: entry(repository)?.origin) }

    func load() async {
        let paths = paths, environment = await loadEnvironment()
        do {
            items = try await background {
                let entries = try RepositoryIndex(paths: paths, environment: environment).entries()
                let local = try GhqRepositories(paths: paths, environment: environment).all()
                // 索引にまだないものも選べるようにする。
                let missing = local.keys.filter { name in !entries.contains { $0.repository == name } }.map { RepositoryEntry(repository: $0) }
                return (entries + missing).sorted { $0.repository < $1.repository }.map { Item(entry: $0, isLocal: local[$0.repository] != nil) }
            }
            error = nil
        } catch {
            self.error = (error as? ToddError)?.message ?? error.localizedDescription
        }
        isLoaded = true
    }

    func update(all: Bool = false) async {
        guard !isUpdating else { return }
        isUpdating = true
        (message, progress) = (nil, nil)
        let paths = paths, environment = await loadEnvironment()
        do {
            let result = try await background { [weak self] in
                try RepositoryIndex(paths: paths, environment: environment).refresh(all: all) { done, total in
                    Task { @MainActor in self?.advance(done, total) }
                }
            }
            message = result.updated.isEmpty && result.failures.isEmpty ? "変わったリポジトリはありません" : "\(result.updated.count)件を更新しました"
            if let first = result.failures.min(by: { $0.key < $1.key }) {
                reportError(ToddError(.failed, "\(result.failures.count)件のリポジトリを要約できませんでした。\n\(first.key): \(first.value)"))
            }
        } catch {
            reportError(error)
        }
        isUpdating = false
        progress = nil
        await load()
    }

    /// 通知は順番どおりに届くとは限らない。
    private func advance(_ done: Int, _ total: Int) {
        guard isUpdating, done >= progress?.done ?? 0 else { return }
        progress = (done, total)
    }

    /// `ghq get` で取得する。オーナーがURLを確かめてから呼ぶ。
    func clone(_ repository: String, from url: String) async {
        guard cloning.insert(repository).inserted else { return }
        let paths = paths, environment = await loadEnvironment()
        do {
            try await background { try GhqRepositories(paths: paths, environment: environment).clone(repository, from: url) }
        } catch {
            reportError(error)
        }
        cloning.remove(repository)
        await load()
    }

    /// 外部のコマンドを待つので、画面とSwiftの並行処理のスレッドを塞がない。
    private func background<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
        }
    }
}
