import Foundation

/// このMacで作業場に使ってよいリポジトリと、その場所。
///
/// タスクの `repository` は同期フォルダにあり、チャットのAIや別の端末からも書き換えられる。
/// worktreeを作るとリポジトリのhookが動き、AIもその中の設定を読むので、オーナーが選んだ場所だけを使う。
public struct RepositoryApprovals: Sendable {
    private let folder: URL
    private var url: URL { folder.appending(path: "repositories.json") }

    public init(paths: ToddPaths) { folder = ToddPaths.protectedSettings(paths.localRoot) }

    /// 認めたリポジトリの、このMacでの場所。
    public func path(of repository: String) throws -> String? {
        guard let path = try read()[repository], Self.isRepository(path) else { return nil }
        return path
    }

    /// オーナーが認めた場所か。
    func isApproved(path: String) throws -> Bool { try read().values.contains(path) && Self.isRepository(path) }

    public func approve(_ repository: String, at path: String) throws {
        let path = Self.expand(path)
        guard Self.isRepository(path) else { throw ToddError(.invalidInput, "Gitリポジトリではありません: \(path)") }
        try FileLock.withLock(at: folder.appending(path: "repositories.lock")) {
            var content = try read()
            content[repository] = path
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try Files.write(encoder.encode(content), to: url, temporary: folder)
        }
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
