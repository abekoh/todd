import Foundation

/// 短い外部コマンドの実行。
enum Command {
    private static let outputLimit = 20_000_000

    struct Result { let status: Int32, output: Data, error: Data }

    static func run(
        _ executable: String, _ arguments: [String], environment: [String: String], input: Data? = nil,
        folder workingFolder: URL? = nil, timeout: TimeInterval
    ) throws -> Result {
        // 入出力にはパイプを使わず、ファイルを使う。画面の端末はforkで起動するので、開いているパイプを引き継ぐ。
        // その端末が動いている間は、パイプが閉じられず、相手が入力の終わりを待ち続けてしまう。
        let folder = URL.temporaryDirectory.appending(path: "todd-command-\(UUIDv7.generate())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ content: Data = Data()) throws -> FileHandle {
            let url = folder.appending(path: name)
            try content.write(to: url)
            return try FileHandle(forUpdating: url)
        }
        let output = try file("output"), error = try file("error")
        let process = Process(), finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingFolder
        process.standardInput = try input.map { try file("input", $0) } ?? FileHandle.nullDevice
        // 環境変数を含むことがあるので、異常終了しても残らないように、開いたらすぐ消す。
        try? FileManager.default.removeItem(at: folder.appending(path: "input"))
        process.standardOutput = output
        process.standardError = error
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw ToddError(.failed, "\(executable) を起動できません: \(error.localizedDescription)")
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                finished.wait()
            }
            throw ToddError(.failed, "\((executable as NSString).lastPathComponent) が\(Int(timeout))秒以内に終わりませんでした")
        }
        // 大きすぎる出力を、メモリに読み込まない。
        for name in ["output", "error"] {
            let size = try folder.appending(path: name).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= outputLimit else { throw ToddError(.failed, "\((executable as NSString).lastPathComponent) の出力が大きすぎます") }
        }
        return try Result(
            status: process.terminationReason == .exit ? process.terminationStatus : -1,
            output: Data(contentsOf: folder.appending(path: "output")), error: Data(contentsOf: folder.appending(path: "error"))
        )
    }
}
