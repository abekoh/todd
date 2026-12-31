import Foundation

/// タスクに記録する作業場。ghqのリポジトリとworktreeの組か、リポジトリを使わないフォルダを表す。
///
/// 場所はMacによって、あることもないこともある。ほかの端末からも書き換えられるので、使う前に `Workspaces` で確かめる。
public struct TaskWorkspace: Codable, Equatable, Hashable, Sendable {
    /// ghqのrootから見た場所。`github.com/example/app` の形
    public var repository: String?
    public var branch: String?
    /// worktreeの場所。作るまでは `nil`
    public var worktree: String?
    /// リポジトリを使わないタスクの、作業フォルダの場所
    public var folder: String?

    public init(repository: String? = nil, branch: String? = nil, worktree: String? = nil, folder: String? = nil) {
        self.repository = repository
        self.branch = branch
        self.worktree = worktree
        self.folder = folder
    }

    static let keys: [(name: String, path: WritableKeyPath<TaskWorkspace, String?> & Sendable)] = [
        ("repository", \.repository), ("branch", \.branch), ("worktree", \.worktree), ("folder", \.folder),
    ]

    /// `ghq get` と `git` に渡すので、オプションや別の場所として解釈される名前を受け付けない。
    public static func isValid(repository: String) -> Bool {
        repository.count <= 200 && repository.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9._-]*(\/[A-Za-z0-9_][A-Za-z0-9._-]*){2,}/) != nil
    }

    public static func isValid(branch: String) -> Bool {
        guard branch.count <= 100, branch.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9._\/#+-]*/) != nil, !branch.contains("..") else { return false }
        return branch.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.hasSuffix(".lock")
        }
    }

    /// ブランチの名前を決めていないときに使う。
    public static func standardBranch(for task: String) -> String { "todd/\(task.suffix(8))" }

    /// 短い名前。同じ名前のリポジトリがほかにもあれば、所有者も付ける。
    public static func label(of repository: String, among others: [String] = []) -> String {
        let parts = repository.split(separator: "/"), name = parts.last.map(String.init) ?? repository
        let isShared = others.contains { $0 != repository && $0.split(separator: "/").last.map(String.init) == name }
        return isShared ? parts.suffix(2).joined(separator: "/") : name
    }

    /// 手順を書くNoteの題。複数のAIが同時に動くタスクでは、リポジトリごとに分ける。
    public static func planTitle(for repository: String, among others: [String]) -> String {
        others.contains { $0 != repository } ? "Plan: \(label(of: repository, among: others))" : "Plan"
    }

    static func validate(_ workspaces: [TaskWorkspace]) throws {
        let repositories = workspaces.compactMap(\.repository)
        for repository in repositories where !isValid(repository: repository) {
            throw ToddError(.invalidInput, "リポジトリは github.com/example/app の形で指定してください: \(repository)")
        }
        guard Set(repositories).count == repositories.count else {
            throw ToddError(.invalidInput, "同じリポジトリを、1つのタスクに2つは登録できません")
        }
        for branch in workspaces.compactMap(\.branch) where !isValid(branch: branch) {
            throw ToddError(.invalidInput, "ブランチの名前に使えない文字があります: \(branch)")
        }
    }
}

extension [TaskWorkspace] {
    public var repositories: [String] { compactMap(\.repository) }
    public subscript(repository repository: String?) -> TaskWorkspace? {
        first { $0.repository == repository }
    }
}

/// ホームからの場所の書き方と、リンクをたどった場所。
public enum LocalPath {
    /// Macによってホームの場所が違っても通じるようにする。
    public static func abbreviate(_ path: String) -> String { (expand(path) as NSString).abbreviatingWithTildeInPath }
    public static func expand(_ path: String) -> String {
        URL(filePath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    /// 場所はAIへの依頼文にも書くので、改行などで指示を紛れ込ませないようにする。
    static func isPlain(_ path: String) -> Bool {
        path.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
    }

    /// リンクをたどり、大文字と小文字も実際の名前にそろえた場所。なければ `nil`。
    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let path = String(cString: resolved)
        return (try? URL(filePath: path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? path
    }

    /// リンクをたどった先が、フォルダそのものか、その中にあるか
    static func isInside(_ path: String, _ folder: String) -> Bool {
        guard let path = canonical(path), let folder = canonical(folder) else { return false }
        return (path + "/").hasPrefix(folder + "/")
    }
}
