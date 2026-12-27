import Foundation
import os

/// プラグインが返す1件。
struct FetchedItem: Decodable {
    let externalId: String
    let occurredAt: Date
    let title: String
    let summary: String?
    let author: String?
    let url: String?
}

struct FetchResult {
    let items: [FetchedItem]
    /// プラグインが決めた形のJSON
    let cursor: String?
    /// 1回で取りきれず、続きがあるか
    let hasMore: Bool
}

/// プラグインを1回実行し、標準入出力でJSONを受け渡す。
enum PluginRunner {
    private static let outputLimit = 20_000_000

    static func fetch(
        _ plugin: Plugin, settings: [String: PluginValue], cursor: String?, environment: [String: String], timeout: TimeInterval = 60
    ) throws -> FetchResult {
        for command in plugin.manifest.requires ?? [] where AgentEnvironment.locate(command, in: environment) == nil {
            throw ToddError(.failed, "\(command) コマンドが見つかりません")
        }
        let output = try run(plugin, input: try request(settings, cursor), environment, timeout)
        return try parse(output)
    }

    private static func request(_ settings: [String: PluginValue], _ cursor: String?) throws -> Data {
        let settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        let cursor = try cursor.map { try JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) }
        return try JSONSerialization.data(withJSONObject: [
            "protocolVersion": PluginManifest.supportedProtocol, "method": "fetch",
            "settings": settings, "cursor": cursor ?? NSNull(),
        ])
    }

    static func parse(_ data: Data) throws -> FetchResult {
        struct Response: Decodable { let items: [FetchedItem], hasMore: Bool? }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let response = try decoder.decode(Response.self, from: data)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let cursor = try object?["cursor"].flatMap { value -> String? in
                if value is NSNull { return nil }
                return String(decoding: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), as: UTF8.self)
            }
            return FetchResult(items: response.items, cursor: cursor, hasMore: response.hasMore ?? false)
        } catch {
            throw ToddError(.failed, "プラグインの応答を読み取れません: \(error)")
        }
    }

    private static func run(_ plugin: Plugin, input: Data, _ environment: [String: String], _ timeout: TimeInterval) throws -> Data {
        let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = plugin.executable
        process.currentDirectoryURL = plugin.folder
        process.environment = environment.filter { !$0.key.hasPrefix("TODD_") }
        (process.standardInput, process.standardOutput, process.standardError) = (stdin, stdout, stderr)

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw ToddError(.failed, "プラグインを起動できません: \(error.localizedDescription)")
        }

        // 読み書きのどれかを待つ間にほかが詰まらないように、別々のスレッドで進める。
        let reading = DispatchGroup()
        let output = Collector(limit: outputLimit), errors = Collector(limit: 100_000)
        let queue = DispatchQueue.global(qos: .utility)
        let writer = stdin.fileHandleForWriting
        // 入力を読まずに終わるプラグインへの書き込みで、TODDが止められないようにする。
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        queue.async {
            try? writer.write(contentsOf: input)
            try? writer.close()
        }
        queue.async(group: reading) { output.read(stdout.fileHandleForReading) }
        queue.async(group: reading) { errors.read(stderr.fileHandleForReading) }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            throw ToddError(.failed, "\(Int(timeout))秒以内に終わりませんでした")
        }
        // プラグインが残した子プロセスが出力を開いたままでも、待ち続けない。
        guard reading.wait(timeout: .now() + 2) == .success else {
            throw ToddError(.failed, "プラグインの出力が閉じられませんでした")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let message = String(decoding: errors.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToddError(.failed, message.isEmpty ? "終了コード \(process.terminationStatus) で終わりました" : String(message.suffix(1000)))
        }
        guard !output.isOverLimit else { throw ToddError(.failed, "プラグインの応答が大きすぎます") }
        return output.data
    }

    /// 上限を超えた分は、相手を詰まらせないように読み捨てる。
    private final class Collector: Sendable {
        private let limit: Int
        private let state = OSAllocatedUnfairLock(initialState: (data: Data(), isOver: false))

        init(limit: Int) { self.limit = limit }

        var data: Data { state.withLock { $0.data } }
        var isOverLimit: Bool { state.withLock { $0.isOver } }

        func read(_ handle: FileHandle) {
            while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
                state.withLock { state in
                    if state.data.count + chunk.count > limit { state.isOver = true } else { state.data += chunk }
                }
            }
        }
    }
}
