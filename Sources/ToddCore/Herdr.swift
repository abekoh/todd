import Foundation

/// `herdr` コマンドの呼び出し。
struct Herdr: Sendable {
    struct Failure: Error {
        let code: String
        let message: String
    }

    enum Status: String, Decodable, Sendable { case idle, working, blocked, done, unknown }

    struct Agent: Decodable, Equatable, Sendable {
        let workspaceId: String
        let agentStatus: Status
        /// 作業を終えて待っている場合に付く。問い合わせの間に始まって終わった作業も、これで分かる。
        let completionSeq: Int?

        var hasWorked: Bool { completionSeq != nil }
    }

    struct Workspace: Decodable, Sendable {
        struct Worktree: Decodable, Sendable { let checkoutPath: String }
        let workspaceId: String
        let worktree: Worktree?
    }

    struct Pane: Decodable, Sendable {
        let paneId: String
        let workspaceId: String
        let cwd: String?
    }

    /// 作業場を作るか開いたときの応答
    struct Opened: Decodable, Sendable {
        struct Worktree: Decodable, Sendable { let path: String }
        let workspace: Workspace
        let worktree: Worktree?
    }

    let environment: [String: String]

    func agents() throws -> [Agent] {
        struct Result: Decodable { let agents: [Agent] }
        return try call(["agent", "list"], as: Result.self).agents
    }

    func workspaces() throws -> [Workspace] {
        struct Result: Decodable { let workspaces: [Workspace] }
        return try call(["workspace", "list"], as: Result.self).workspaces
    }

    func panes() throws -> [Pane] {
        struct Result: Decodable { let panes: [Pane] }
        return try call(["pane", "list"], as: Result.self).panes
    }

    func createWorktree(repository: String, branch: String, label: String) throws -> Opened {
        try call(
            ["worktree", "create", "--cwd", repository, "--branch", branch, "--label", label, "--no-focus"],
            timeout: 120, as: Opened.self
        )
    }

    func openWorktree(repository: String, path: String, label: String) throws -> Opened {
        try call(["worktree", "open", "--cwd", repository, "--path", path, "--label", label, "--no-focus"], as: Opened.self)
    }

    func createWorkspace(folder: String, label: String) throws -> Opened {
        try call(["workspace", "create", "--cwd", folder, "--label", label, "--no-focus"], as: Opened.self)
    }

    /// AIがすぐ作業を始めると、起動していても時間切れになる。結果は `agents()` で確かめる。
    func startAgent(_ name: String, kind: String, pane: String, arguments: [String]) throws {
        try run(["agent", "start", name, "--kind", kind, "--pane", pane, "--timeout", "4000", "--"] + arguments)
    }

    func focus(_ workspace: String) throws { try run(["workspace", "focus", workspace]) }
    func close(_ workspace: String) throws { try run(["workspace", "close", workspace]) }
    func removeWorktree(_ workspace: String) throws { try run(["worktree", "remove", "--workspace", workspace], timeout: 120) }

    // MARK: 実行

    private struct Response<Value: Decodable>: Decodable { let result: Value }

    private func call<Value: Decodable>(_ arguments: [String], timeout: TimeInterval = 20, as type: Value.Type) throws -> Value {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = try run(arguments, timeout: timeout)
        do {
            return try decoder.decode(Response<Value>.self, from: data).result
        } catch {
            throw ToddError(.failed, "herdrの応答を読み取れません: \(error)")
        }
    }

    @discardableResult
    private func run(_ arguments: [String], timeout: TimeInterval = 20) throws -> Data {
        guard let executable = AgentEnvironment.locate("herdr", in: environment) else {
            throw Failure(code: "herdr_not_found", message: "herdr コマンドが見つかりません")
        }
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        // 失敗の理由も同じ形のJSONで届くので、まとめて読む。
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
        } catch {
            throw ToddError(.failed, "herdrを起動できません: \(error.localizedDescription)")
        }
        let limit = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: limit)
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        limit.cancel()
        if process.terminationReason == .exit, process.terminationStatus == 0 { return data }

        struct ErrorOutput: Decodable {
            struct Detail: Decodable { let code: String, message: String }
            let error: Detail
        }
        if let detail = try? JSONDecoder().decode(ErrorOutput.self, from: data).error {
            throw Failure(code: detail.code, message: detail.message)
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failure(
            code: process.terminationReason == .exit ? "failed" : "timeout",
            message: process.terminationReason == .exit ? "herdrが失敗しました: \(text.suffix(500))" : "herdrが応答しません"
        )
    }
}

extension Herdr.Failure {
    /// オーナーに見せる説明
    var error: ToddError {
        switch code {
        case "server_not_running": ToddError(.failed, "herdrが起動していません。ターミナルで herdr を実行してから、やり直してください")
        case "dirty_worktree_requires_force":
            ToddError(.failed, "未コミットの変更があるため、片付けを中止しました。コミットするか、変更を取り消してからやり直してください")
        default: ToddError(.failed, message)
        }
    }
}
