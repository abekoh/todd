import Foundation
import Yams

/// プラグインの設定項目の値。
public enum PluginValue: Codable, Equatable, Sendable {
    case string(String), number(Double), boolean(Bool)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .boolean(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(json)
    }

    private var json: AnyEncodable {
        switch self {
        case .string(let value): AnyEncodable(value)
        case .number(let value): Int(exactly: value).map(AnyEncodable.init) ?? AnyEncodable(value)
        case .boolean(let value): AnyEncodable(value)
        }
    }

    public var text: String {
        switch self {
        case .string(let value): value
        case .number(let value): Int(exactly: value).map(String.init) ?? String(value)
        case .boolean(let value): String(value)
        }
    }

    private struct AnyEncodable: Encodable {
        let value: any Encodable
        init(_ value: any Encodable) { self.value = value }
        func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
    }
}

/// `plugin.yaml` の内容。
public struct PluginManifest: Decodable, Equatable, Sendable {
    public struct Setting: Decodable, Equatable, Sendable {
        public enum Kind: String, Decodable, Sendable {
            case string, number, boolean, choice
            /// 複数行の文字列。ボタンの入力だけに指定できる。
            case text
        }

        public let key: String
        public let label: String
        public let type: Kind
        let `default`: PluginValue?
        public let choices: [String]?
        /// 選択肢を、ダイアログを開くときにプラグインから取得するか。ボタンの入力だけに指定できる。
        public let dynamic: Bool?
        /// 空のままでは実行できないか。ボタンの入力だけに指定できる。
        public let required: Bool?

        /// 複数行の入力の上限
        static let textLimit = 5000

        /// 宣言された既定の値
        public var defaultText: String? { `default`?.text }

        /// いまの値。設定になければ既定の値で、それもなければ空にする。
        public func text(in configuration: PluginConfiguration) -> String { configuration.settings[key] ?? `default`?.text ?? "" }

        /// 設定に書かれた文字列を、型に合わせて解釈する。`fetched` は、動的な選択肢で取得した値。
        public func parse(_ text: String, fetched: [String]? = nil) throws -> PluginValue {
            let choices = dynamic == true ? fetched : choices
            let value: PluginValue? = switch type {
            // 長すぎる値は、確認のときに読みきれないので受け付けない。
            case .string: text.count <= 500 ? .string(text) : nil
            case .text: text.count <= Self.textLimit ? .string(text) : nil
            case .number: Double(text).flatMap { $0.isFinite ? .number($0) : nil }
            case .boolean: Bool(text).map(PluginValue.boolean)
            case .choice: choices?.contains(text) == true ? .string(text) : nil
            }
            guard let value else {
                let expected = switch type {
                case .string: "500文字まで"
                case .text: "\(Self.textLimit)文字まで"
                case .number: "数値"
                case .boolean: "true か false"
                default: (choices ?? []).joined(separator: "、")
                }
                throw ToddError(.invalidInput, "\(key) に指定できる値ではありません: \(Plugin.visible(String(text.prefix(100))))(\(expected))")
            }
            return value
        }
    }

    public struct Link: Decodable, Equatable, Sendable {
        let pattern: String
        let label: String
    }

    /// 何をするプラグインか
    public enum Kind: String, Codable, Sendable {
        /// 外部のサービスから取得し、タイムラインに流す
        case timeline
        /// AIの端末を動かす
        case terminal
    }

    /// 端末のプラグインの、任意の機能
    public struct Terminal: Decodable, Equatable, Sendable {
        /// 端末を、そのツールの画面にも並べて名前を付けられるか
        let arrange: Bool?
        /// そのツールの画面で端末を開くボタンの名前。開けなければ書かない。
        public let openLabel: String?
        /// 端末の中で動くプログラムが、自分の端末のIDを知る環境変数。オーナーが開いたAIの端末を開くために使う。
        let idVariable: String?
        /// 動いているAIに文を送れるか
        let send: Bool?
    }

    /// タスク、Note、Daily Noteに置くボタン
    public struct Action: Decodable, Equatable, Sendable, Identifiable {
        public enum Target: String, Decodable, Sendable, CaseIterable { case task, note, daily }

        public let id: String
        public let label: String
        public let target: Target
        /// SF Symbolsの名前
        public let icon: String?
        /// この専用キーがあるタスクにだけ出す
        let when: String?
        /// この専用キーがあるタスクには出さない
        let unless: String?
        public let inputs: [Setting]?
        /// 押すとすぐに開くURLの場所。`jira.url` のように、専用キーと中のキーを `.` でつなぐ。実行ファイルは呼ばない。
        let open: String?

        /// URLを開くだけのボタンか
        public var opensURL: Bool { open != nil }

        /// `open` の場所にあるURL。開けるものがなければ `nil`。
        public func url(in data: [String: JSONValue]) -> URL? {
            guard let open else { return nil }
            var value = JSONValue.object(data)
            for key in open.split(separator: ".", omittingEmptySubsequences: false) {
                guard case .object(let object) = value, let next = object[String(key)] else { return nil }
                value = next
            }
            guard case .string(let text) = value, let url = URL(string: text), ExternalLink.isAllowed(url) else { return nil }
            return url
        }

        public var hasDynamicInputs: Bool { inputs?.contains { $0.dynamic == true } == true }
    }

    /// 完了の画面のチェックボックス
    public struct Completion: Decodable, Equatable, Sendable {
        public enum Failure: String, Decodable, Sendable {
            /// 失敗したら、タスクを完了にしない
            case stop
            /// 失敗しても、完了にして理由を見せる
            case `continue`
        }

        public let label: String
        /// 初めから選んでおくか
        public let checked: Bool?
        public let onFailure: Failure?
        let when: String?
    }

    /// タスクの詳細の欄と、ツリーの行の表示
    public struct Display: Decodable, Equatable, Sendable {
        public enum Refresh: String, Decodable, Sendable {
            /// タスクを開いたとき
            case open
            /// `fetchInterval` ごとに、未完了のタスクをまとめて
            case interval
        }

        /// 欄の見出し。書かなければ、プラグインの名前
        public let title: String?
        let refresh: [Refresh]?
        let when: String?

        public var refreshes: [Refresh] { refresh ?? [.open] }
    }

    /// ボタンから始めるチャット
    public struct Chat: Decodable, Equatable, Sendable {
        /// そのチャットのAIが、確認なしで使えるコマンド。`acli jira` のように、先頭の語を書く。
        public let commands: [String]?
    }

    /// 通知を受け取れる出来事
    public enum Event: String, Codable, Sendable, CaseIterable {
        case created, moved, started, done, reopened, deleted, waiting

        /// 画面に出す名前
        var label: String {
            switch self {
            case .created: "作成"
            case .moved: "移動"
            case .started: "作業の開始"
            case .done: "完了"
            case .reopened: "完了の取り消し"
            case .deleted: "削除"
            case .waiting: "待ち状態の変化"
            }
        }
    }

    static let supportedProtocol = 1

    public let id: String
    public let name: String
    public let version: String
    let protocolVersion: Int
    private let kind: Kind?
    /// SF Symbolsの名前
    public let icon: String
    /// サービスのロゴなど、`icon` の代わりに見せる画像。1色とみなし、背景に合わせて黒か白で見せる。
    let iconImage: String?
    let executable: String
    public let requires: [String]?
    /// `requires` のコマンドがないときに見せる、導入の方法
    let setup: String?
    let terminal: Terminal?
    let fetchInterval: Double?
    public let settings: [Setting]?
    let links: [Link]?
    /// `false` なら、タイムラインの取得をしない
    let fetch: Bool?
    /// このプラグインだけが使う、frontmatterのキー
    public let frontmatter: [String]?
    public let actions: [Action]?
    public let completion: Completion?
    public let view: Display?
    public let events: [Event]?
    public let chat: Chat?

    public var type: Kind { kind ?? .timeline }
}

/// 使えるプラグイン。
public struct Plugin: Equatable, Sendable, Identifiable {
    public let manifest: PluginManifest
    let folder: URL
    let executable: URL
    public let iconImage: URL?
    /// 端末を外のアプリで開くボタンの名前。開けないプラグインなら `nil`。
    public var openLabel: String? { manifest.terminal?.openLabel }

    /// タイムラインの取得をするか
    public var fetches: Bool { manifest.type == .timeline && manifest.fetch != false }
    /// このプラグインだけが使う、frontmatterのキー
    public var dataKeys: [String] { manifest.frontmatter ?? [] }
    /// このプラグインが始めたチャットのAIが、確認なしで使えるコマンド
    public var chatCommands: [String] { manifest.chat?.commands ?? [] }

    /// 取得のほかに行うこと。有効にする前に、オーナーに見せる。何もなければ空。
    public var extensionSummary: [String] {
        var lines: [String] = []
        let buttons = (manifest.actions ?? []).map(\.label)
        if !buttons.isEmpty { lines.append("ボタン: \(buttons.joined(separator: "、"))") }
        if let completion = manifest.completion { lines.append("完了の画面: \(completion.label)") }
        if manifest.view != nil { lines.append("タスクの詳細とツリーの表示") }
        if let events = manifest.events, !events.isEmpty { lines.append("通知: \(events.map(\.label).joined(separator: "、"))") }
        if !dataKeys.isEmpty { lines.append("frontmatterのキー: \(dataKeys.joined(separator: "、"))") }
        if !chatCommands.isEmpty { lines.append("チャットのAIが確認なしで使うコマンド: \(chatCommands.joined(separator: "、"))") }
        if !lines.isEmpty { lines.insert("有効にすると、タスクの内容がこのプラグインに渡る。", at: 0) }
        return lines
    }

    public var id: String { manifest.id }
    public var name: String { manifest.name }
    /// 画面に出せる形にした版
    public var displayVersion: String { TimelineStore.singleLine(manifest.version, limit: 40) }
    /// アプリに同梱したものか
    public var isBundled: Bool { folder.deletingLastPathComponent().path == PluginCatalog.bundled?.resolvingSymlinksInPath().path }
    /// 取得の間隔(秒)。短すぎる指定は、相手のサービスに負担をかけるので1分に直す。
    var interval: TimeInterval { max(60, manifest.fetchInterval ?? 300) }

    /// 有効にする前にオーナーへ見せる設定。読み取れない値があれば、書かれているまま見せる。
    ///
    /// `config.yaml` はAIや別の端末からも書き換えられる。改行や見えない文字で別の設定に見せかけられないように、
    /// 値を引用符で囲み、紛らわしい文字は `\u{202E}` のような形で見せる。
    public func describe(_ configuration: PluginConfiguration?) -> String {
        let values = (try? settings(configuration).mapValues(\.text)) ?? configuration?.settings ?? [:]
        return (values.sorted { $0.key < $1.key }.map { "\(Self.visible($0.key)): \"\(Self.visible($0.value))\"" } + extensionSummary)
            .joined(separator: "\n")
    }

    /// 制御文字や見えない文字を、見える形にする。
    public static func visible(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            if scalar == "\"" || scalar == "\\" { return "\\\(scalar)" }
            let properties = scalar.properties
            let isHidden = switch properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse, .surrogate: true
            case .spaceSeparator: scalar != " " && scalar != "\u{3000}"
            default: properties.isDefaultIgnorableCodePoint
            }
            return isHidden ? "\\u{\(String(scalar.value, radix: 16, uppercase: true))}" : String(Character(scalar))
        }.joined()
    }

    /// `isSource` は、取り込む前のフォルダを調べるときに指定する。置くときに `id` の名前に変えるので、フォルダの名前は問わない。
    init(folder: URL, isSource: Bool = false) throws {
        guard let yaml = try Files.readText(folder.appending(path: "plugin.yaml")) else {
            throw ToddError(.failed, "plugin.yamlがありません")
        }
        do {
            manifest = try YAMLDecoder().decode(PluginManifest.self, from: yaml)
        } catch {
            throw ToddError(.failed, "plugin.yamlを読み取れません: \(error)")
        }
        guard manifest.id != "todd" else { throw ToddError(.failed, "id の todd はTODDが使用しています") }
        guard manifest.id.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,63}/) != nil, isSource || manifest.id == folder.lastPathComponent else {
            throw ToddError(.failed, "idには英小文字、数字、- を使い\(isSource ? "、64文字以内にして" : "、フォルダの名前と同じにして")ください: \(Self.visible(manifest.id))")
        }
        guard !isSource || !PluginCatalog.bundledIDs.contains(manifest.id) else {
            throw ToddError(.failed, "id の \(manifest.id) は、TODDに同梱したプラグインが使用しています")
        }
        // 名前はチャットの端末にも書くので、改行で送信されたり、制御文字として解釈されたりしないようにする。
        guard !manifest.name.isEmpty, manifest.name == TimelineStore.singleLine(manifest.name, limit: 40) else {
            throw ToddError(.failed, "nameは、改行や見えない文字を含まない40文字以内にしてください: \(Self.visible(manifest.name))")
        }
        for text in [manifest.setup, manifest.terminal?.openLabel].compactMap(\.self) {
            guard text == TimelineStore.singleLine(text, limit: 200) else {
                throw ToddError(.failed, "setupとopenLabelは、改行や見えない文字を含まない200文字以内にしてください: \(Self.visible(text))")
            }
        }
        guard manifest.protocolVersion == PluginManifest.supportedProtocol else {
            throw ToddError(.failed, "対応していないprotocolVersionです: \(manifest.protocolVersion)")
        }
        try Self.validateExtensions(manifest)
        self.folder = folder.resolvingSymlinksInPath()
        let root = self.folder
        func file(_ path: String) -> URL? {
            let url = root.appending(path: path).standardizedFileURL.resolvingSymlinksInPath()
            return url.path.hasPrefix(root.path + "/") ? url : nil
        }
        // ほかの場所の実行ファイルを指していると、置き場所を分けて守っている意味がなくなる。
        guard let executable = file(manifest.executable), FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ToddError(.failed, "プラグインのフォルダに実行ファイルがありません: \(manifest.executable)")
        }
        self.executable = executable
        iconImage = manifest.iconImage.flatMap(file)
        if let path = manifest.iconImage, iconImage.map({ FileManager.default.isReadableFile(atPath: $0.path) }) != true {
            throw ToddError(.failed, "プラグインのフォルダにiconImageの画像がありません: \(path)")
        }
    }

    /// TODDがfrontmatterで使うキー。プラグインの専用キーにはできない。
    static let reservedKeys: Set<String> = [
        "id", "title", "type", "parent", "group", "scheduledOn", "order", "waiting", "workspaces", "github", "outputs",
        "registeredAt", "doneAt", "deletedAt",
    ]

    private static func validateExtensions(_ manifest: PluginManifest) throws {
        func fail(_ message: String) -> ToddError { ToddError(.failed, message) }
        func label(_ text: String, _ name: String) throws {
            guard !text.isEmpty, text == TimelineStore.singleLine(text, limit: 40) else {
                throw fail("\(name)は、改行や見えない文字を含まない40文字以内にしてください: \(visible(text))")
            }
        }
        let keys = manifest.frontmatter ?? [], actions = manifest.actions ?? []
        let hasExtensions = manifest.fetch != nil || !keys.isEmpty || !actions.isEmpty || manifest.completion != nil
            || manifest.view != nil || manifest.events != nil || manifest.chat != nil
        if manifest.type == .terminal, hasExtensions {
            throw fail("fetch、frontmatter、actions、completion、view、events、chatは、タイムラインのプラグインだけが指定できます")
        }
        for key in keys {
            guard key.wholeMatch(of: /[a-z][A-Za-z0-9_-]{0,63}/) != nil else {
                throw fail("frontmatterのキーは、英小文字で始め、英数字、_、- を64文字以内で使ってください: \(visible(key))")
            }
            guard !reservedKeys.contains(key) else { throw fail("frontmatterの \(key) はTODDが使用しています") }
        }
        guard Set(keys).count == keys.count else { throw fail("frontmatterに同じキーがあります") }
        func declared(_ key: String?, _ name: String) throws {
            guard let key, !keys.contains(key) else { return }
            throw fail("\(name)には、frontmatterに宣言したキーを指定してください: \(visible(key))")
        }

        var ids: Set<String> = []
        for action in actions {
            guard action.id.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,63}/) != nil else {
                throw fail("actionsのidには英小文字、数字、- を使ってください: \(visible(action.id))")
            }
            guard ids.insert(action.id).inserted else { throw fail("actionsに同じidがあります: \(action.id)") }
            try label(action.label, "actionsのlabel")
            if action.target == .daily, action.when != nil || action.unless != nil {
                throw fail("targetがdailyのactionsには、whenとunlessを指定できません")
            }
            try declared(action.when, "when")
            try declared(action.unless, "unless")
            if let open = action.open {
                let path = open.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                guard action.target != .daily, action.inputs?.isEmpty != false else {
                    throw fail("openは、targetがtaskかnoteで、inputsのないactionsだけに指定できます")
                }
                guard path.allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil }) else {
                    throw fail("openは、jira.url のように、キーを . でつないで指定してください: \(visible(open))")
                }
                try declared(path.first, "open")
            }
            var inputs: Set<String> = []
            for input in action.inputs ?? [] {
                guard inputs.insert(input.key).inserted else { throw fail("inputsに同じkeyがあります: \(visible(input.key))") }
                guard input.key.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil else {
                    throw fail("inputsのkeyには英数字、_、- を使ってください: \(visible(input.key))")
                }
                try label(input.label, "inputsのlabel")
                if input.required == true, input.type == .boolean { throw fail("booleanにはrequiredを指定できません: \(input.key)") }
                if input.dynamic == true, input.type != .choice { throw fail("dynamicはchoiceだけに指定できます: \(input.key)") }
                if input.type == .choice, input.dynamic != true, input.choices?.isEmpty != false {
                    throw fail("choiceには、choicesかdynamic: trueが要ります: \(input.key)")
                }
            }
        }
        if manifest.settings?.contains(where: { $0.dynamic == true }) == true { throw fail("settingsにはdynamicを指定できません") }
        if manifest.settings?.contains(where: { $0.type == .text || $0.required != nil }) == true {
            throw fail("settingsには、textとrequiredを指定できません")
        }
        try validateCommands(manifest.chat?.commands ?? [])
        if let completion = manifest.completion {
            try label(completion.label, "completionのlabel")
            try declared(completion.when, "completionのwhen")
        }
        if let view = manifest.view {
            if let title = view.title { try label(title, "viewのtitle") }
            try declared(view.when, "viewのwhen")
        }
    }

    /// ほかのプログラムを動かせて、何でも実行できてしまうので、確認なしでは使わせないコマンド。`todd` は、TODDが決めた範囲だけを許す。
    /// 名前の後ろに版が付いたもの(`python3.12` など)も含める。
    private static let forbiddenCommands: Set<String> = [
        "todd", "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "env", "eval", "exec", "command", "builtin",
        "xargs", "find", "sudo", "doas", "nohup", "nice", "time", "timeout", "caffeinate", "watch", "script", "ssh",
        "open", "launchctl", "make", "awk", "gawk", "sed", "python", "ruby", "perl", "php", "lua", "node", "deno", "bun",
        "npx", "npm", "pnpm", "yarn", "uv", "uvx", "pip", "pipx", "go", "cargo", "swift", "osascript", "mise", "brew", "docker",
        "xcrun", "busybox", "tmux", "screen", "expect", "tclsh", "parallel", "bunx", "pwsh", "gfind", "gsed",
    ]
    /// `git` のうち、ほかのプログラムを動かすか、その設定を書き換えるサブコマンド
    private static let forbiddenGitCommands: Set<String> = ["bisect", "config", "difftool", "filter-branch", "mergetool", "rebase", "submodule"]

    /// AIの許可の書式に埋め込むので、`*` や区切りの文字で、宣言より広い範囲を許せないようにする。
    private static func validateCommands(_ commands: [String]) throws {
        guard commands.count <= 20 else { throw ToddError(.failed, "chatのcommandsは20件までです") }
        for command in commands {
            let words = command.split(separator: " ", omittingEmptySubsequences: false)
            let name = words[0].lowercased().replacing(/[-_.0-9]+$/, with: "")
            // コマンド名だけを許すと範囲が広すぎるので、サブコマンドまで求める。
            guard command.count <= 100, words.count >= 2, words.allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil }),
                  !forbiddenCommands.contains(name),
                  name != "git" || !forbiddenGitCommands.contains(String(words[1])) else {
                throw ToddError(.failed, "chatのcommandsには、acli jira のように、コマンド名とサブコマンドを空白1つで区切って指定してください。シェルやインタープリター、todd は指定できません: \(visible(command))")
            }
        }
    }

    /// 設定に書かれた値と既定値を合わせる。
    public func settings(_ configuration: PluginConfiguration?) throws -> [String: PluginValue] {
        var result: [String: PluginValue] = [:]
        for setting in manifest.settings ?? [] {
            result[setting.key] = try configuration?.settings[setting.key].map { try setting.parse($0) } ?? setting.default
        }
        return result
    }

    /// Linksでの表示名。担当するリンクでなければ `nil`。
    public func label(for url: URL) -> String? {
        manifest.links?.first { Self.matches(url.absoluteString, $0.pattern) }?.label
    }

    /// `*` を任意の文字列とみなして比べる。
    static func matches(_ text: String, _ pattern: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false)
        guard parts.count > 1 else { return text == pattern }
        guard text.hasPrefix(parts[0]) else { return false }
        var rest = text.dropFirst(parts[0].count)
        for part in parts.dropFirst().dropLast() where !part.isEmpty {
            guard let range = rest.firstRange(of: part) else { return false }
            rest = rest[range.upperBound...]
        }
        return rest.hasSuffix(parts.last!)
    }
}

/// 同梱のプラグインと、このMacに追加したプラグイン。
public struct PluginCatalog: Equatable, Sendable {
    public private(set) var plugins: [Plugin] = []
    /// 読み込めなかったフォルダと、その理由
    public private(set) var problems: [FileProblem] = []

    /// タイムラインに流すプラグイン
    public var timeline: [Plugin] { plugins.filter { $0.manifest.type == .timeline } }
    /// タイムラインの取得をするプラグイン
    public var sources: [Plugin] { plugins.filter(\.fetches) }
    /// AIの端末を動かすプラグイン
    public var terminals: [Plugin] { plugins.filter { $0.manifest.type == .terminal } }

    public subscript(id: String) -> Plugin? { plugins.first { $0.id == id } }

    /// 同じIDなら、先に書いたフォルダのものを使う。
    public init(folders: [URL]) {
        for folder in folders {
            let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for child in children.sorted(by: { $0.path < $1.path }) where child.hasDirectoryPath {
                do {
                    let plugin = try Plugin(folder: child)
                    guard self[plugin.id] == nil else { continue }
                    try checkDataKeys(of: plugin)
                    plugins.append(plugin)
                } catch {
                    problems.append(FileProblem(kind: .invalid, file: child.path, taskId: nil, message: (error as? ToddError)?.message ?? "\(error)"))
                }
            }
        }
    }

    /// ほかのプラグインが使うキーは使えない。同じ `id` のものは、置き換える相手なので比べない。
    func checkDataKeys(of plugin: Plugin) throws {
        for other in plugins where other.id != plugin.id {
            if let key = plugin.dataKeys.first(where: other.dataKeys.contains) {
                throw ToddError(.failed, "frontmatterの \(key) は、\(other.name)が使用しています")
            }
        }
    }

    /// 同梱のプラグインのID。同じIDのものを追加しても、同梱のものが優先されて動かない。
    static let bundledIDs: Set<String> = ["gmail", "github", "hc"]

    public init(paths: ToddPaths) { self.init(folders: [Self.bundled, paths.plugins].compactMap(\.self)) }

    /// アプリに同梱したプラグインの場所。CLIはアプリの中の `Contents/Helpers` にあり、別の場所からのリンクで起動されることもある。
    fileprivate static var bundled: URL? { bundledResource("plugins") }

    /// アプリの `Contents/Resources` にあるフォルダ。アプリの外で動いていれば `nil`。
    public static func bundledResource(_ name: String) -> URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        return contents.lastPathComponent == "Contents" ? contents.appending(path: "Resources/\(name)", directoryHint: .isDirectory) : nil
    }

    /// リンクを担当するプラグイン
    public func plugin(for url: URL) -> Plugin? { plugins.first { $0.label(for: url) != nil } }
}
