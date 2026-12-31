import Foundation
import Testing
@testable import ToddCore

/// オーナーのリポジトリに触れないように、決まったフォルダだけを見る `ghq` を置く。
enum FakeGhq {
    /// `ghq` を使える環境変数を返す。
    static func install(in root: URL) throws -> [String: String] {
        let bin = root.appending(path: "bin", directoryHint: .isDirectory), source = root.appending(path: "src", directoryHint: .isDirectory)
        for folder in [bin, source] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try script("ghq", """
            root='\(source.path)'
            case "$1" in
            root) echo "$root" ;;
            list) find "$root" -maxdepth 4 -name .git | sed 's,/.git$,,' ;;
            get) path=${2#https://}; mkdir -p "$root/$path" && git init -q "$root/$path" ;;
            esac
            """, in: bin)
        return ["PATH": "\(bin.path):/usr/bin:/bin", "HOME": root.path, "GIT_DIR": "/nowhere"]
    }

    static func script(_ name: String, _ body: String, in folder: URL) throws {
        let url = folder.appending(path: name)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @discardableResult
    static func git(_ arguments: [String]) throws -> String {
        let result = try Command.run(
            "/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments,
            environment: ProcessInfo.processInfo.environment.merging(["GIT_CONFIG_GLOBAL": "/dev/null"]) { $1 }, timeout: 30
        )
        try #require(result.status == 0, "\(String(decoding: result.error, as: UTF8.self))")
        return String(decoding: result.output, as: UTF8.self)
    }
}
