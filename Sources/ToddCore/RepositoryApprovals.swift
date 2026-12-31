import Foundation

/// このMacで作業場に使ってよいリポジトリと、その場所。
///
/// タスクの `repository` は同期フォルダにあり、チャットのAIや別の端末からも書き換えられる。
/// worktreeを作るとリポジトリのhookが動き、AIもその中の設定を読むので、オーナーが選んだ場所だけを使う。
public struct RepositoryApprovals: Sendable {
    private let folder: URL
    private let shared: [URL]
    private var url: URL { folder.appending(path: "repositories.json") }

    public init(paths: ToddPaths) {
        folder = ToddPaths.protectedSettings(paths.localRoot)
        shared = [paths.dataRoot, paths.localRoot]
    }

    /// 認めたリポジトリの、このMacでの場所。
    /// 認めたあとでリンクに差し替えられた場所は、認めていないものとして扱う。
    public func path(of repository: String) throws -> String? {
        guard let path = try read()[repository], Self.isRepository(path), Self.canonical(path) == path, !isShared(path) else { return nil }
        return path
    }

    /// リンクの先があとで変わっても別の場所を使わないように、たどった先の場所を記録する。
    public func approve(_ repository: String, at path: String) throws {
        let expanded = Self.expand(path)
        guard Self.isRepository(expanded), let path = Self.canonical(expanded) else {
            throw ToddError(.invalidInput, "Gitリポジトリではありません: \(expanded)")
        }
        guard !isShared(path) else {
            throw ToddError(.invalidInput, "TODDのデータのフォルダにあるリポジトリは使えません: \(path)")
        }
        try FileLock.withLock(at: folder.appending(path: "repositories.lock")) {
            var content = try read()
            content[repository] = path
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try Files.write(encoder.encode(content), to: url, temporary: folder)
        }
    }

    /// AIや別の端末も書き込める場所か。hookなどを後から差し替えられるので、`.git` がリンクなら、その先も調べる。
    private func isShared(_ path: String) -> Bool {
        let targets = [path, path + "/.git"].compactMap(Self.canonical)
        return shared.compactMap { Self.canonical($0.path) }.contains { folder in
            targets.contains { ($0 + "/").hasPrefix(folder + "/") }
        }
    }

    /// リンクをたどり、大文字と小文字も実際の名前にそろえた場所。なければ `nil`。
    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let path = String(cString: resolved)
        return (try? URL(filePath: path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? path
    }

    private func read() throws -> [String: String] {
        guard let data = try Files.readIfExists(url) else { return [:] }
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw ToddError(.failed, "\(url.path) を読み取れません: \(error)")
        }
    }

    /// タスクに書く形。Macによってホームの場所が違っても通じるようにする。
    public static func abbreviate(_ path: String) -> String { (expand(path) as NSString).abbreviatingWithTildeInPath }
    public static func expand(_ path: String) -> String {
        URL(filePath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    /// worktreeでは `.git` がファイルになる。
    public static func isRepository(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: URL(filePath: path).appending(path: ".git").path)
    }
}
