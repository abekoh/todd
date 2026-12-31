import Foundation

/// このMacで `ghq` が管理しているリポジトリ。
///
/// オーナーが自分で取得したものなので、作業場に使うことを1つずつ確認しない。その代わり、ここにないものは使わない。
public struct GhqRepositories: Sendable {
    private let environment: [String: String]
    /// 別の端末やAIが書き込める場所。hookなどを差し替えられるので、ここにあるリポジトリは使わない。
    private let shared: [URL]

    public init(paths: ToddPaths, environment: [String: String]) {
        self.environment = environment
        shared = [paths.dataRoot, paths.localRoot]
    }

    /// 名前(`github.com/example/app`)ごとの場所
    public func all() throws -> [String: String] {
        let roots = try ghq(["root", "--all"]).map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var result: [String: String] = [:]
        for path in try ghq(["list", "--full-path"]) {
            guard let root = roots.filter({ path.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { continue }
            let name = String(path.dropFirst(root.count))
            // 複数のrootに同じものがあれば、ghqが先に挙げた方を使う。
            guard result[name] == nil, TaskWorkspace.isValid(repository: name), let canonical = usable(path) else { continue }
            result[name] = canonical
        }
        return result
    }

    /// 名前の一部やこのMacでの場所からも探す。このMacにないものは、完全な名前ならそのまま返す。
    public func resolve(_ reference: String) throws -> String {
        let all = try all()
        if all[reference] != nil { return reference }
        if reference.hasPrefix("~") || reference.hasPrefix("/") {
            let path = LocalPath.canonical(LocalPath.expand(reference))
            guard let name = all.first(where: { $0.value == path })?.key else {
                throw ToddError(.notFound, "ghqが管理しているリポジトリではありません: \(reference)")
            }
            return name
        }
        let matches = all.keys.filter { $0.hasSuffix("/" + reference) }.sorted()
        if matches.count == 1 { return matches[0] }
        guard matches.isEmpty else {
            throw ToddError(.invalidInput, "複数のリポジトリに一致します: \(matches.joined(separator: "、"))")
        }
        guard TaskWorkspace.isValid(repository: reference) else { throw ToddError(.notFound, "リポジトリが見つかりません: \(reference)") }
        return reference
    }

    /// URLのリポジトリを返す。このMacになければ取得する。
    public func get(_ url: String) throws -> (repository: String, path: String) {
        guard let name = Self.name(ofURL: url) else {
            throw ToddError(.invalidInput, "リポジトリのURLは、HTTPSかSSHで指定してください: \(url)")
        }
        if let path = try all()[name] { return (name, path) }
        try clone(name, from: url)
        guard let path = try all()[name] else { throw ToddError(.failed, "取得したリポジトリが、ghqの一覧にありません: \(name)") }
        return (name, path)
    }

    /// `ghq get` で取得する。
    public func clone(_ repository: String, from url: String) throws {
        // 索引は同期フォルダにあるので、名前と違うリポジトリを取得させられないようにする。
        guard TaskWorkspace.isValid(repository: repository), Self.name(ofURL: url) == repository else {
            throw ToddError(.invalidInput, "取得元のURLが、リポジトリの名前と合いません: \(url)")
        }
        _ = try ghq(["get", url], timeout: 1800)
        guard try all()[repository] != nil else { throw ToddError(.failed, "取得したリポジトリが、ghqの一覧にありません: \(repository)") }
    }

    /// 取得元。索引のURLが名前と合わなければ、名前から作る。
    public static func url(of repository: String, origin: String?) -> String {
        if let origin, name(ofURL: origin) == repository { return origin }
        return "https://\(repository)"
    }

    /// GitのURLが表すリポジトリの名前。HTTPSとSSHだけを受け付ける。
    static func name(ofURL url: String) -> String? {
        // `git@github.com:example/app` は、SSHのURLと同じ意味になる。
        let url = url.wholeMatch(of: /([A-Za-z0-9_][A-Za-z0-9_.-]*@[A-Za-z0-9.-]+):([^\/].*)/).map { "ssh://\($0.1)/\($0.2)" } ?? url
        let pattern = /(?:https:\/\/|ssh:\/\/(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?)([A-Za-z0-9.-]+)(?::[0-9]+)?\/(.+?)(?:\.git)?\/?/
        guard let match = url.wholeMatch(of: pattern) else { return nil }
        let name = "\(match.1)/\(match.2)"
        return TaskWorkspace.isValid(repository: name) ? name : nil
    }

    /// 記録されたworktreeが、使ってよい場所にある同じ名前のリポジトリのものなら返す。短い間隔で呼ぶので、`ghq` には尋ねない。
    func worktree(at path: String, of repository: String) -> LinkedWorktree? {
        guard LocalPath.isPlain(path), let worktree = LinkedWorktree(LocalPath.expand(path)), usable(worktree.repository) != nil,
              worktree.repository.lowercased().hasSuffix("/" + repository.lowercased()) else { return nil }
        return worktree
    }

    /// 使ってよい場所なら、リンクをたどった先を返す。`.git` がリンクなら、その先も調べる。
    private func usable(_ path: String) -> String? {
        guard let canonical = LocalPath.canonical(path), let git = LocalPath.canonical(canonical + "/.git") else { return nil }
        let isShared = shared.contains { folder in [canonical, git].contains { LocalPath.isInside($0, folder.path) } }
        return isShared ? nil : canonical
    }

    private func ghq(_ arguments: [String], timeout: TimeInterval = 30) throws -> [String] {
        guard let executable = AgentEnvironment.locate("ghq", in: environment) else {
            throw ToddError(.failed, "ghq コマンドが見つかりません。`brew install ghq` などで導入してください")
        }
        let result = try Command.run(executable, arguments, environment: Git.environment(environment), timeout: timeout)
        guard result.status == 0 else { throw ToddError(.failed, "ghqが失敗しました: \(Git.message(result.error))") }
        return String(decoding: result.output, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

/// 画面のないところで動かす `git`。
struct Git: Sendable {
    let folder: String
    let environment: [String: String]

    /// 別のリポジトリを指す変数を引き継がず、パスワードを尋ねて止まらないようにする。
    static func environment(_ environment: [String: String]) -> [String: String] {
        let kept = ["GIT_SSH", "GIT_SSH_COMMAND"]
        var result = environment.filter { !$0.key.hasPrefix("GIT_") || kept.contains($0.key) }
        result["GIT_TERMINAL_PROMPT"] = "0"
        return result
    }

    static func message(_ error: Data) -> String {
        String(decoding: error.suffix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func run(_ arguments: String..., timeout: TimeInterval = 300) throws -> String {
        guard let executable = AgentEnvironment.locate("git", in: environment) else { throw ToddError(.failed, "git コマンドが見つかりません") }
        let result = try Command.run(executable, ["-C", folder] + arguments, environment: Self.environment(environment), timeout: timeout)
        guard result.status == 0 else { throw ToddError(.failed, "gitが失敗しました: \(Self.message(result.error))") }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 失敗を「ない」とみなしてよい問い合わせに使う。
    func ask(_ arguments: String...) -> String? {
        guard let executable = AgentEnvironment.locate("git", in: environment),
              let result = try? Command.run(executable, ["-C", folder] + arguments, environment: Self.environment(environment), timeout: 60),
              result.status == 0 else { return nil }
        let text = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
