import Foundation

public struct TerminalSize: Codable, Equatable, Sendable {
    let cols: Int, rows: Int

    public init(cols: Int, rows: Int) { (self.cols, self.rows) = (max(cols, 20), max(rows, 5)) }
}

/// AIの端末を動かすプラグインの呼び出し。
struct TerminalPlugin: Sendable {
    struct Terminal: Decodable, Equatable, Sendable {
        let id: String
        let tab: String
        let isLive: Bool
        let exitCode: Int?
        /// 外から止められたか。自分で終わったか分からないプラグインでは `nil` になる。
        var wasKilled: Bool? = nil
        /// AIの状態。分からないプラグインやAIでは `nil` になる。
        let state: RunningAgent.State?
        /// 端末を画面に表示するコマンド
        let attach: [String]
    }

    /// 外のアプリで端末をまとめる単位
    struct Group: Encodable, Equatable, Sendable {
        /// worktreeのもとのリポジトリ。外のアプリでは、その下に並べる。
        struct Parent: Encodable, Equatable, Sendable { let name: String, folder: String }

        let id: String, name: String
        var parent: Parent?
    }
    /// `group` が `nil` なら、外のアプリには並べない。
    struct Placement: Encodable, Equatable, Sendable { let tab: String, group: Group?, title: String }

    struct Start: Encodable, Sendable {
        let tab: String
        /// `nil` なら、外のアプリには並べない。
        let group: Group?
        let name: String
        let command: [String]
        let folder: String
        let environment: [String: String]
        /// 起動元から引き継がせない環境変数
        let unsetEnvironment: [String]
        let size: TerminalSize
    }

    let plugin: Plugin
    let settings: [String: PluginValue]
    let environment: [String: String]

    private struct Request: Encodable {
        let protocolVersion = PluginManifest.supportedProtocol
        let method: String
        let settings: [String: PluginValue]
        var tab: String?
        var terminal: String?
        var group: Group?
        var start: Start?
        var tabs: [Placement]?
        var text: String?
    }

    private struct Response: Decodable { let terminals: [Terminal]?, terminal: Terminal?, isComplete: Bool?, isSent: Bool? }

    func terminals() throws -> [Terminal] {
        guard let terminals = try call(request("list")).terminals else { throw invalid("terminalsがありません") }
        return terminals
    }

    func start(_ start: Start) throws -> Terminal {
        var request = request("start")
        request.start = start
        guard let terminal = try call(request).terminal, terminal.tab == start.tab else { throw invalid("terminalがありません") }
        return terminal
    }

    /// タブの端末をすべて止め、一覧から消す。なければ何もしない。
    func stop(_ tab: String) throws {
        var request = request("stop")
        request.tab = tab
        _ = try call(request)
    }

    /// 端末を外のアプリにも並べる。まだできない分が残っていれば `false` を返す。
    func arrange(_ tabs: [Placement]) throws -> Bool {
        guard plugin.manifest.terminal?.arrange == true, !tabs.isEmpty else { return true }
        var request = request("arrange")
        request.tabs = tabs
        return try call(request).isComplete ?? true
    }

    func open(_ tab: String, in group: Group) throws {
        var request = request("open")
        (request.tab, request.group) = (tab, group)
        _ = try call(request)
    }

    /// タブのない端末を、IDを指定して開く。
    func open(terminal: String) throws {
        var request = request("open")
        request.terminal = terminal
        _ = try call(request)
    }

    var canSend: Bool { plugin.manifest.terminal?.send == true }

    /// 応答を終えているAIに文を送る。AIが動き出していたり、許可を待っていたりして送らなかったら `false` を返す。
    ///
    /// オーナーが端末で書いている途中なら、ツールが書き終わるのを待つことがあるので、長めに待つ。
    func send(_ text: String, to tab: String) throws -> Bool {
        var request = request("send")
        (request.tab, request.text) = (tab, text)
        return try call(request, timeout: 90).isSent ?? true
    }

    private func request(_ method: String) -> Request { Request(method: method, settings: settings) }

    private func call(_ request: Request, timeout: TimeInterval = 20) throws -> Response {
        let output = try PluginRunner.run(plugin, input: JSONEncoder().encode(request), environment, timeout)
        do {
            return try JSONDecoder().decode(Response.self, from: output)
        } catch {
            throw invalid("\(error)")
        }
    }

    private func invalid(_ reason: String) -> ToddError {
        ToddError(.failed, "プラグイン \(plugin.name) の応答を読み取れません: \(reason)")
    }
}

/// AIの端末に使うプラグイン。
///
/// 使うものは `config.yaml` で選び、Mac間で共有する。一方、動いているAIは、起動したプラグインでしか止められない。
/// そこで、このMacで使用中のものを別に記録し、切り替えるまではそちらを使う。
public struct TerminalSelection: Sendable {
    public struct Choice: Codable, Equatable, Sendable {
        public let plugin: String
        let settings: [String: String]
    }

    /// 使用中のものの記録。一度使ったあとで何も使っていなければ、`choice` を `nil` にする。
    private struct Record: Codable { var choice: Choice? }

    static let standard = "hc"

    private let tasks: TaskStore
    private let folder: URL
    private var url: URL { folder.appending(path: "terminal-in-use.json") }

    public init(tasks: TaskStore) {
        self.tasks = tasks
        // Codexのチャットが書き換えられるlocalRootには置かない。
        folder = ToddPaths.protectedSettings(tasks.paths.localRoot)
    }

    /// `config.yaml` で選ばれているもの
    public func configured() throws -> Choice {
        let configuration = try tasks.configuration(), id = configuration.terminal ?? Self.standard
        return Choice(plugin: id, settings: configuration.plugins[id]?.settings ?? [:])
    }

    /// いま使うもの。使用中のものがなければ、`config.yaml` に従う。
    public func current() throws -> Choice { try record()?.choice ?? configured() }

    /// 一度でも使用中のものを記録したか。以前の版から移したばかりかを見分ける。
    func hasRecord() throws -> Bool { try record() != nil }

    private func record() throws -> Record? {
        guard let data = try Files.readIfExists(url) else { return nil }
        do {
            return try JSONDecoder().decode(Record.self, from: data)
        } catch {
            throw ToddError(.failed, "\(url.path) を読み取れません: \(error)")
        }
    }

    /// 使い始めたことを記録する。AIを起動する前に呼ぶ。
    func begin(_ choice: Choice) throws {
        try locked {
            if let current = try record()?.choice {
                guard current == choice else { throw ToddError(.failed, "AIの端末に使うツールが切り替わりました。もう一度試してください") }
                return
            }
            try write(choice)
        }
    }

    /// 使い終えたことを記録する。動いているAIを止めてから呼ぶ。
    func release() throws { try locked { try write(nil) } }

    private func locked(_ body: () throws -> Void) throws { try FileLock.withLock(at: folder.appending(path: "terminal.lock"), body) }

    private func write(_ choice: Choice?) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try Files.write(encoder.encode(Record(choice: choice)), to: url, temporary: folder)
    }

    func load(environment: [String: String]) throws -> TerminalPlugin {
        let used = try record()?.choice, choice = try used ?? configured()
        let plugin = PluginCatalog(paths: tasks.paths).terminals.first { $0.id == choice.plugin }
        // 同じ名前で追加されたものを、選んでいないのに使わないようにする。
        guard let plugin, try used != nil || plugin.isBundled || tasks.configuration().terminal != nil else {
            throw ToddError(.notFound, "AIの端末に使うツール「\(Plugin.visible(choice.plugin))」が、このMacにありません。プラグインを追加するか、設定で別のツールを選んでください")
        }
        return TerminalPlugin(plugin: plugin, settings: try plugin.settings(PluginConfiguration(settings: choice.settings)), environment: environment)
    }
}
