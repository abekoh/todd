import Foundation

/// タスクの作業場。このMacにある、作業専用のフォルダ。
public struct Workspace: Codable, Equatable, Sendable {
    public let path: String
    /// worktreeのもとのリポジトリ。タスク用のフォルダなら `nil`。
    public let repository: String?
}

/// 作業場の作成と片付け。GUIとCLIの両方が使う。
///
/// 書き換えられると別の場所でAIやGitのhookが動くので、記録はCodexのチャットが書き込めない場所に置く。
public struct Workspaces: Sendable {
    private let paths: ToddPaths
    private let environment: [String: String]
    private var folder: URL { ToddPaths.protectedSettings(paths.localRoot) }
    private var file: URL { folder.appending(path: "workspaces.json") }

    public init(paths: ToddPaths, environment: [String: String]) {
        self.paths = paths
        self.environment = environment
    }

    public func all() throws -> [String: Workspace] {
        guard let data = try Files.readIfExists(file) else { return [:] }
        do {
            return try JSONDecoder().decode([String: Workspace].self, from: data)
        } catch {
            throw ToddError(.failed, "\(file.path) を読み取れません: \(error)")
        }
    }

    /// 作業場がなければ作る。
    func prepare(_ item: TaskItem) throws -> Workspace {
        if let current = try all()[item.id], FileManager.default.fileExists(atPath: current.path) {
            if current.repository == nil { try requireWorkFolder(current.path, of: item.id) }
            return current
        }
        let workspace: Workspace
        if let repository = item.repository {
            guard let path = try RepositoryApprovals(paths: paths).path(of: repository) else {
                throw ToddError(.confirmationRequired, "このMacで使ってよいか確認していないリポジトリです: \(repository)")
            }
            workspace = Workspace(path: try addWorktree(of: path, for: item.id), repository: path)
        } else {
            let folder = paths.workFolder(item.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try requireWorkFolder(folder.path, of: item.id)
            workspace = Workspace(path: folder.path, repository: nil)
        }
        try update { $0[item.id] = workspace }
        return workspace
    }

    /// worktreeを消す。ブランチと、タスク用のフォルダは残す。
    func remove(_ task: String) throws {
        guard let workspace = try all()[task] else { return }
        if let repository = workspace.repository, FileManager.default.fileExists(atPath: workspace.path) {
            // `--force` を付けないので、未コミットの変更があればGitが断る。
            try git(repository, ["worktree", "remove", workspace.path])
        }
        try update { $0[task] = nil }
    }

    /// 端末を止める前に、片付けられるかを調べる。
    func requireClean(_ task: String) throws {
        guard let workspace = try all()[task], workspace.repository != nil, FileManager.default.fileExists(atPath: workspace.path) else { return }
        guard try git(workspace.path, ["status", "--porcelain"]).isEmpty else {
            throw ToddError(.failed, "未コミットの変更があるため、片付けを中止しました。コミットするか、変更を取り消してからやり直してください")
        }
    }

    private func addWorktree(of repository: String, for task: String) throws -> String {
        let short = String(task.suffix(8)), branch = "todd/\(short)"
        let path = paths.worktrees.appending(path: "\(URL(filePath: repository).lastPathComponent)-\(short)").path
        try FileManager.default.createDirectory(at: paths.worktrees, withIntermediateDirectories: true)
        // 手作業で消されたworktreeの登録が残っていると、同じブランチを使えない。
        try git(repository, ["worktree", "prune"])
        // 前に片付けた作業を再開するときは、残しておいたブランチを使う。
        let exists = try !git(repository, ["branch", "--list", branch]).isEmpty
        try git(repository, ["worktree", "add"] + (exists ? [path, branch] : ["-b", branch, path]))
        return path
    }

    @discardableResult
    private func git(_ folder: String, _ arguments: [String]) throws -> String {
        guard let executable = AgentEnvironment.locate("git", in: environment) else { throw ToddError(.failed, "git コマンドが見つかりません") }
        // 別のリポジトリを指す変数を引き継がない。
        let environment = environment.filter { !$0.key.hasPrefix("GIT_") }
        let result = try Command.run(executable, ["-C", folder] + arguments, environment: environment, timeout: 300)
        guard result.status == 0 else {
            throw ToddError(.failed, "gitが失敗しました: \(String(decoding: result.error.suffix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 同期フォルダの中なので、別の端末から、外の場所へのリンクを置かれるおそれがある。
    private func requireWorkFolder(_ path: String, of task: String) throws {
        func resolve(_ path: String) -> String {
            guard let resolved = realpath(path, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        guard resolve(path) == URL(filePath: resolve(paths.dataRoot.path)).appending(path: "work/\(task)").path else {
            throw ToddError(.failed, "作業フォルダが、データのフォルダの外を指しています: \(path)")
        }
    }

    private func update(_ change: (inout [String: Workspace]) -> Void) throws {
        try FileLock.withLock(at: folder.appending(path: "workspaces.lock")) {
            var content = try all()
            change(&content)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try Files.write(encoder.encode(content), to: file, temporary: folder)
        }
        ChangeNotification.post()
    }
}
