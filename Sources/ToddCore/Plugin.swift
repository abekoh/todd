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
        public enum Kind: String, Decodable, Sendable { case string, number, boolean, choice }

        public let key: String
        public let label: String
        public let type: Kind
        let `default`: PluginValue?
        public let choices: [String]?

        /// いまの値。設定になければ既定の値で、それもなければ空にする。
        public func text(in configuration: PluginConfiguration) -> String { configuration.settings[key] ?? `default`?.text ?? "" }

        /// 設定に書かれた文字列を、型に合わせて解釈する。
        public func parse(_ text: String) throws -> PluginValue {
            let value: PluginValue? = switch type {
            // 長すぎる値は、確認のときに読みきれないので受け付けない。
            case .string: text.count <= 500 ? .string(text) : nil
            case .number: Double(text).flatMap { $0.isFinite ? .number($0) : nil }
            case .boolean: Bool(text).map(PluginValue.boolean)
            case .choice: choices?.contains(text) == true ? .string(text) : nil
            }
            guard let value else {
                let expected = switch type {
                case .string: "500文字まで"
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
        return values.sorted { $0.key < $1.key }.map { "\(Self.visible($0.key)): \"\(Self.visible($0.value))\"" }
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

    /// 設定に書かれた値と既定値を合わせる。
    public func settings(_ configuration: PluginConfiguration?) throws -> [String: PluginValue] {
        var result: [String: PluginValue] = [:]
        for setting in manifest.settings ?? [] {
            result[setting.key] = try configuration?.settings[setting.key].map(setting.parse) ?? setting.default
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
                    if self[plugin.id] == nil { plugins.append(plugin) }
                } catch {
                    problems.append(FileProblem(kind: .invalid, file: child.path, taskId: nil, message: (error as? ToddError)?.message ?? "\(error)"))
                }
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
