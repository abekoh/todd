import Foundation

/// 短い外部コマンドの実行。
enum Command {
    struct Result { let status: Int32, output: Data, error: Data }

    static func run(
        _ executable: String, _ arguments: [String], environment: [String: String], input: Data? = nil, timeout: TimeInterval
    ) throws -> Result {
        // hcが起動する常駐プロセスは出力を開いたままにするので、パイプでは読み終わらない。ファイルで受け取る。
        let folder = URL.temporaryDirectory.appending(path: "todd-hc-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        // 応答を待たずに入力が閉じても、`hc connect` は応答してから終わる。
        process.standardInput = try input.map { try file("input", $0) } ?? FileHandle.nullDevice
        // 環境変数を含むことがあるので、異常終了しても残らないように、開いたらすぐ消す。
        try? FileManager.default.removeItem(at: folder.appending(path: "input"))
        process.standardOutput = output
        process.standardError = error
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw Failure(message: "\(executable) を起動できません: \(error.localizedDescription)")
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            finished.wait()
            throw Failure(message: "\((executable as NSString).lastPathComponent) が応答しません")
        }
        return try Result(
            status: process.terminationReason == .exit ? process.terminationStatus : -1,
            output: Data(contentsOf: folder.appending(path: "output")), error: Data(contentsOf: folder.appending(path: "error"))
        )
    }

    static func locate(_ command: String, in environment: [String: String]) -> String? {
        (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/\(command)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
