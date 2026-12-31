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
    struct Placement: Encodable, Equatable, Sendable { let tab: String, group: Group, title: String }

    struct Start: Encodable, Sendable {
        let tab: String
        let group: Group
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
    }

    private struct Response: Decodable { let terminals: [Terminal]?, terminal: Terminal?, isComplete: Bool? }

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

    private func request(_ method: String) -> Request { Request(method: method, settings: settings) }

    private func call(_ request: Request) throws -> Response {
        let output = try PluginRunner.run(plugin, input: JSONEncoder().encode(request), environment, 20)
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

/// このMacでAIの端末に使うプラグイン。
///
/// このプラグインは、AIを起動するコマンドと環境変数を受け取る。差し替えられると影響が大きいので、
/// オーナーが選んだものと、そのときの設定だけを使う。選ばなければ、同梱のhc版を使う。
public struct TerminalSelection: Sendable {
    public struct Choice: Codable, Equatable, Sendable {
        public let plugin: String
        let settings: [String: String]

        /// 使うのは選んだときの設定なので、`config.yaml` だけを変えても反映されない。
        public func state(_ id: String, _ configuration: [String: PluginConfiguration]) -> PluginApprovals.State {
            guard id == plugin else { return .disabled }
            return settings == configuration[id]?.settings ?? [:] ? .enabled : .changed
        }
    }

    static let standard = Choice(plugin: "hc", settings: [:])

    private let paths: ToddPaths
    private let folder: URL
    private var url: URL { folder.appending(path: "terminal.json") }

    public init(paths: ToddPaths) {
        self.paths = paths
        folder = ToddPaths.protectedSettings(paths.localRoot)
    }

    public func read() throws -> Choice { try recorded() ?? Self.standard }

    private func recorded() throws -> Choice? {
        guard let data = try Files.readIfExists(url) else { return nil }
        do {
            return try JSONDecoder().decode(Choice.self, from: data)
        } catch {
            throw ToddError(.failed, "\(url.path) を読み取れません: \(error)")
        }
    }

    public func choose(_ plugin: Plugin, _ configuration: PluginConfiguration?) throws {
        guard plugin.manifest.type == .terminal else { throw ToddError(.invalidInput, "\(plugin.name)は、端末のプラグインではありません") }
        _ = try plugin.settings(configuration)
        try FileLock.withLock(at: folder.appending(path: "terminal.lock")) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let choice = Choice(plugin: plugin.id, settings: configuration?.settings ?? [:])
            try Files.write(encoder.encode(choice), to: url, temporary: folder)
        }
        ChangeNotification.post()
    }

    func load(environment: [String: String]) throws -> TerminalPlugin {
        let recorded = try recorded(), choice = recorded ?? Self.standard
        let plugin = PluginCatalog(paths: paths).terminals.first { $0.id == choice.plugin }
        // 同じ名前で追加されたものを、選んでいないのに使わないようにする。
        guard let plugin, recorded != nil || plugin.isBundled else {
            throw ToddError(.notFound, "端末のプラグインが見つかりません: \(choice.plugin)")
        }
        return TerminalPlugin(plugin: plugin, settings: try plugin.settings(PluginConfiguration(settings: choice.settings)), environment: environment)
    }
}
