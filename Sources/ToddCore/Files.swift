import Foundation

/// TODDが読み書きする場所。
public struct ToddPaths: Sendable {
    /// クラウドで同期するフォルダ
    public let dataRoot: URL
    /// このMacだけのフォルダ
    public let localRoot: URL

    public init(dataRoot: URL, localRoot: URL) {
        self.dataRoot = dataRoot
        self.localRoot = localRoot
    }

    var tasks: URL { dataRoot.appending(path: "tasks", directoryHint: .isDirectory) }
    var trash: URL { dataRoot.appending(path: "trash", directoryHint: .isDirectory) }
    var daily: URL { dataRoot.appending(path: "daily", directoryHint: .isDirectory) }
    var config: URL { dataRoot.appending(path: "config.yaml") }
    /// 更新の前後では、古いアプリと新しい `todd` が同時に動くことがある。互いの索引を作り直さないように、版ごとに分ける。
    var index: URL { localRoot.appending(path: "index-\(TaskIndex.version).sqlite") }
    var state: URL { localRoot.appending(path: "state.sqlite") }
    var locks: URL { localRoot.appending(path: "locks", directoryHint: .isDirectory) }
    /// Claude Codeに渡すスキル。hookも書ける形式なので、同期フォルダにも、Codexが書き込めるlocalRootにも置かない。
    var claudePlugin: URL {
        localRoot.deletingLastPathComponent()
            .appending(path: "\(localRoot.lastPathComponent)-claude-plugin", directoryHint: .isDirectory)
    }
    /// AIに書き換えられては困る、このMacの設定。
    static func protectedSettings(_ localRoot: URL) -> URL {
        localRoot.deletingLastPathComponent()
            .appending(path: "\(localRoot.lastPathComponent)-settings", directoryHint: .isDirectory)
    }
    /// 追加したプラグイン。実行ファイルなので、AIが確認なしで書き込める場所には置かない。
    public var plugins: URL {
        localRoot.deletingLastPathComponent()
            .appending(path: "\(localRoot.lastPathComponent)-plugins", directoryHint: .isDirectory)
    }
    /// 以前の版が使っていた、リポジトリのないタスクの作業フォルダ
    func legacyWorkFolder(_ id: String) -> URL { dataRoot.appending(path: "work/\(id)", directoryHint: .isDirectory) }
    /// worktreeを、ghqと同じ並びで置く場所。空白を含む場所では動かない開発ツールがあるので、既定ではホームの直下に置く。
    var worktrees: URL { workRoot("worktrees") }
    /// リポジトリのないタスクの作業フォルダを置く場所
    var workspaces: URL { workRoot("workspaces") }
    private func workRoot(_ name: String) -> URL {
        localRoot.standardizedFileURL.path == Self.standardLocalRoot.standardizedFileURL.path
            ? .homeDirectory.appending(path: name, directoryHint: .isDirectory)
            : localRoot.deletingLastPathComponent().appending(path: "\(localRoot.lastPathComponent)-\(name)", directoryHint: .isDirectory)
    }
    /// リポジトリの索引
    public var repositories: URL { dataRoot.appending(path: "repositories.yaml") }
    var temporary: URL { localRoot.appending(path: "tmp", directoryHint: .isDirectory) }

    public func taskFile(_ id: String) -> URL { tasks.appending(path: "\(id).md") }
    func trashFile(_ id: String) -> URL { trash.appending(path: "\(id).md") }
    public func dailyNote(_ date: LocalDate) -> URL { daily.appending(path: "\(date).md") }

    /// 環境変数と設定から場所を決める。環境変数はテストと一時的な切り替えのためにある。
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> ToddPaths {
        let localRoot = localRoot(environment)
        if let dataRoot = environment["TODD_DATA_DIR"] {
            return ToddPaths(dataRoot: directory(dataRoot), localRoot: localRoot)
        }
        guard let configured = try DataLocation(localRoot: localRoot).read().dataRoot else {
            let standard = URL.homeDirectory.appending(path: "todd", directoryHint: .isDirectory)
            return ToddPaths(dataRoot: standard, localRoot: localRoot)
        }
        let dataRoot = directory(configured)
        // クラウドのフォルダが外れているときに、空のフォルダを作って使い始めないようにする。
        guard FileManager.default.fileExists(atPath: dataRoot.path) else {
            throw ToddError(.failed, "データの保存先が見つかりません: \(dataRoot.path)")
        }
        return ToddPaths(dataRoot: dataRoot, localRoot: localRoot)
    }

    /// アプリの起動時に場所を決める。以前の版が `local.json` に書いた保存先を、チャットを始める前に引き継ぐ。
    public static func resolveForApp(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> ToddPaths {
        try DataLocation(localRoot: localRoot(environment)).adoptLegacy()
        return try resolve(environment: environment)
    }

    /// このMacで使う保存先を変える。ファイルは移動しない。
    public static func setDataRoot(
        _ path: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let root = directory(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ToddError(.notFound, "フォルダが見つかりません: \(root.path)")
        }
        try DataLocation(localRoot: localRoot(environment)).write(root.path)
        try LocalStateFile(localRoot: localRoot(environment)).update { $0.selectedTask = nil }
        ChangeNotification.post()
    }

    private static func localRoot(_ environment: [String: String]) -> URL {
        environment["TODD_LOCAL_DIR"].map(directory)
            ?? standardLocalRoot
    }

    private static var standardLocalRoot: URL { .applicationSupportDirectory.appending(path: "TODD", directoryHint: .isDirectory) }

    static func directory(_ path: String) -> URL {
        URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory).standardizedFileURL
    }
}

struct CompletionRequest: Codable, Equatable, Sendable { let task: String, requestedAt: Date }

/// このMacだけの状態。
public struct LocalState: Codable, Equatable, Sendable {
    public var machineId: String?
    /// `machineId` を作ったMacの機体のID
    var host: String?
    /// 以前の版が使っていた保存先。いまは `DataLocation` に書く。
    var dataRoot: String?
    public var selectedTask: String?
    /// CLIが頼んだ、完了の画面を開くタスク。アプリが受け取ったら消す。
    var completion: CompletionRequest?

    public init() {}
}

/// 同期フォルダの場所。
///
/// localRootにはCodexのチャットも書き込める。保存先はチャットの作業フォルダになるので、そこに置くと、
/// Codexが次の起動で書き込める範囲を自分で広げられてしまう。そのため、localRootの外に置く。
struct DataLocation {
    struct Content: Codable { var dataRoot: String? }

    let localRoot: URL
    private var folder: URL { ToddPaths.protectedSettings(localRoot) }
    private var url: URL { folder.appending(path: "location.json") }

    func read() throws -> Content {
        guard let data = try Files.readIfExists(url) else {
            return Content(dataRoot: try LocalStateFile(localRoot: localRoot).read().dataRoot)
        }
        do {
            return try JSONDecoder().decode(Content.self, from: data)
        } catch {
            throw ToddError(.failed, "\(url.path) を読み取れません: \(error)")
        }
    }

    func write(_ dataRoot: String?) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try Files.write(encoder.encode(Content(dataRoot: dataRoot)), to: url, temporary: folder)
    }

    /// 既定の保存先を使っていても書く。このファイルがある限り、`local.json` の値は使わない。
    func adoptLegacy() throws {
        if try Files.readIfExists(url) == nil { try write(try read().dataRoot) }
    }
}

struct LocalStateFile {
    let localRoot: URL
    private var url: URL { localRoot.appending(path: "local.json") }

    func read() throws -> LocalState {
        guard let data = try Files.readIfExists(url) else { return LocalState() }
        do {
            return try JSONDecoder().decode(LocalState.self, from: data)
        } catch {
            throw ToddError(.failed, "\(url.path) を読み取れません: \(error)")
        }
    }

    /// DBの複製の名前に使う、このMacのID。
    ///
    /// 移行アシスタントなどで別のMacに写されたら、同じ複製に書き込まないように作り直す。
    /// ファイル名になるので、AIにも書き換えられるこのファイルの値は、形を確かめてから使う。
    func machine(host: String) throws -> String {
        func current(_ state: LocalState) -> String? {
            guard let id = state.machineId, UUID(uuidString: id) != nil, state.host == nil || state.host == host else { return nil }
            return id.lowercased()
        }
        if let state = try? read(), state.host != nil, let id = current(state) { return id }
        var id = ""
        try update { state in
            id = current(state) ?? UUIDv7.generate()
            (state.machineId, state.host) = (id, host)
        }
        return id
    }

    func update(_ change: (inout LocalState) throws -> Void) throws {
        try FileLock.withLock(at: localRoot.appending(path: "locks/local.lock")) {
            var state = try read()
            try change(&state)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try Files.write(encoder.encode(state), to: url, temporary: localRoot.appending(path: "tmp"))
        }
    }
}

enum Files {
    /// リンクをすべてたどった場所。なければ `nil`
    static func realPath(_ url: URL) -> String? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return String(cString: path)
    }

    static func readIfExists(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    static func readText(_ url: URL) throws -> String? {
        guard let data = try readIfExists(url) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ToddError(.failed, "UTF-8として読み取れません: \(url.path)")
        }
        return text
    }

    /// 書き終えてから置き換える。一時ファイルは、クラウドに送られないように同期フォルダの外に作る。
    static func write(_ data: Data, to url: URL, temporary: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: true)
        let draft = temporary.appending(path: UUIDv7.generate())
        try data.write(to: draft)
        if rename(draft.path, url.path) == 0 { return }
        let code = errno
        try? manager.removeItem(at: draft)
        // 保存先が別のボリュームにあると名前の変更では置き換えられない。
        guard code == EXDEV else {
            throw ToddError(.failed, "\(url.path) に書き込めません: \(String(cString: strerror(code)))")
        }
        try data.write(to: url, options: .atomic)
    }
}

/// プロセス間とスレッド間の排他。異常終了したプロセスのロックはOSが解放する。
enum FileLock {
    static func withLock<Result>(at url: URL, timeout: TimeInterval = 10, _ body: () throws -> Result) throws -> Result {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw ToddError(.failed, "ロックファイルを開けません: \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }

        let deadline = ContinuousClock.now + .seconds(timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else {
                throw ToddError(.failed, "ロックを取得できません: \(String(cString: strerror(errno)))")
            }
            guard ContinuousClock.now < deadline else {
                throw ToddError(.failed, "ほかの処理が書き込み中です。しばらくしてからやり直してください")
            }
            usleep(5_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}
