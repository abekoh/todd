import CryptoKit
import Foundation

/// 作業場に置く `.todd`。どのタスクの作業場かを、そこで動くAIのhookに伝える。
///
/// 誰でも置けるファイルなので、中身は信用せず、タスクの側にも同じ作業場の記録があるときだけ使う。
struct WorkMarker: Codable, Equatable {
    static let name = ".todd"

    let task: String
    var repository: String?

    /// `.todd` を書く。オーナーやリポジトリのファイルがあれば、上書きせずに `false` を返す。
    func write(to folder: String) throws -> Bool {
        let path = "\(folder)/\(Self.name)"
        var info = stat()
        if lstat(path, &info) == 0 {
            guard let old = Self.read(folder) else { return false }
            if old == self { return true }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try (encoder.encode(self) + Data("\n".utf8)).write(to: URL(filePath: path), options: .atomic)
        return true
    }

    /// TODDが書いたものだけを読む。リンクや大きなファイルは読まない。
    static func read(_ folder: String) -> WorkMarker? {
        let path = "\(folder)/\(name)"
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 10_000,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(WorkMarker.self, from: data)
    }

    static func remove(from folder: String) {
        if read(folder) != nil { try? FileManager.default.removeItem(atPath: "\(folder)/\(name)") }
    }

    /// `path` から上へ探す。無関係なAIからも呼ばれるので、DBや外部のコマンドは使わない。
    static func find(from path: String) -> (marker: WorkMarker, folder: String)? {
        guard var folder = LocalPath.canonical(path) else { return nil }
        while true {
            if let marker = read(folder) { return (marker, folder) }
            guard folder != "/", !folder.isEmpty else { return nil }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }
}

/// 作業場の内容を表す値。前に進み具合を書いたときから、ファイルが変わったかを調べる。
enum WorkFingerprint {
    private static let fileLimit = 5000

    /// 調べきれなければ `nil`。
    static func of(_ workspace: Workspace, environment: [String: String]) -> String? {
        workspace.repository == nil ? files(in: workspace.path) : tree(of: workspace.path, environment)
    }

    /// いまの内容をコミットしたときのツリー。コミットしただけでは変わらない。
    /// リポジトリに何も残さないように、索引とオブジェクトは一時フォルダに作る。
    private static func tree(of folder: String, _ environment: [String: String]) -> String? {
        let git = Git(folder: folder, environment: environment), manager = FileManager.default
        guard let executable = AgentEnvironment.locate("git", in: environment),
              let index = git.ask("rev-parse", "--path-format=absolute", "--git-path", "index"),
              let objects = git.ask("rev-parse", "--path-format=absolute", "--git-path", "objects") else { return nil }
        let temporary = URL.temporaryDirectory.appending(path: "todd-tree-\(UUIDv7.generate())", directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: temporary) }
        do {
            try manager.createDirectory(at: temporary.appending(path: "objects"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if manager.fileExists(atPath: index) { try manager.copyItem(atPath: index, toPath: temporary.appending(path: "index").path) }
            var variables = Git.environment(environment)
            variables["GIT_INDEX_FILE"] = temporary.appending(path: "index").path
            variables["GIT_OBJECT_DIRECTORY"] = temporary.appending(path: "objects").path
            variables["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = objects
            for arguments in [["add", "-A", "--", ".", ":(exclude)\(WorkMarker.name)"], ["write-tree"]] {
                let result = try Command.run(executable, ["-C", folder] + arguments, environment: variables, timeout: 10)
                guard result.status == 0 else { return nil }
                if arguments == ["write-tree"] { return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        } catch {}
        return nil
    }

    private static func files(in folder: String) -> String? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: URL(filePath: folder), includingPropertiesForKeys: keys) else { return nil }
        var lines: [String] = []
        for case let url as URL in enumerator where ![WorkMarker.name, ".DS_Store"].contains(url.lastPathComponent) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            lines.append("\(url.path)\0\(values.fileSize ?? 0)\0\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            guard lines.count <= fileLimit else { return nil }
        }
        return SHA256.hash(data: Data(lines.sorted().joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
