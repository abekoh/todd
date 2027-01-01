import Foundation
import Yams

public enum BuiltInGroup: String, CaseIterable, Codable, Sendable {
    case done, draft, today, tomorrow, later

    public var displayName: String {
        switch self {
        case .done: "Done"
        case .draft: "Draft"
        case .today: "Today"
        case .tomorrow: "Tomorrow"
        case .later: "Later"
        }
    }
}

/// 表示上のグループ。
public enum GroupID: Hashable, Sendable {
    case builtIn(BuiltInGroup)
    case custom(String)

    /// `config.yaml` とCLIの出力で使う識別子。
    public var identifier: String {
        switch self {
        case .builtIn(let group): group.rawValue
        case .custom(let id): id
        }
    }
}

public struct GroupDefinition: Equatable, Sendable {
    public var id: GroupID
    public var name: String
}

public struct TypeDefinition: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// SF Symbolsの名前
    public var icon: String

    public init(id: String, name: String, icon: String) {
        self.id = id
        self.name = name
        self.icon = icon
    }

    public static let other = "other"

    public static func isValid(id: String) -> Bool { id.wholeMatch(of: /[a-z0-9][a-z0-9-]*/) != nil }

    public static let builtIn = [
        TypeDefinition(id: "coding", name: "コーディング", icon: "chevron.left.forwardslash.chevron.right"),
        TypeDefinition(id: "design", name: "設計", icon: "pencil.and.ruler"),
        TypeDefinition(id: "study", name: "検討", icon: "lightbulb"),
        TypeDefinition(id: "review", name: "レビュー", icon: "checklist"),
        TypeDefinition(id: "meeting", name: "ミーティング準備", icon: "person.2"),
        TypeDefinition(id: other, name: "その他", icon: "circle"),
    ]
}

/// プラグインの設定。値は文字列で持ち、型はマニフェストに従って解釈する。
public struct PluginConfiguration: Equatable, Sendable {
    /// タイムラインのプラグインを使うか。書かれていなければ `nil` で、使わない。
    public var enabled: Bool?
    public var settings: [String: String]

    public init(enabled: Bool? = nil, settings: [String: String] = [:]) { (self.enabled, self.settings) = (enabled, settings) }
}

/// 画面の開閉と表示。書かれていない項目は `nil` とし、既定に従う。
public struct LayoutConfiguration: Equatable, Sendable {
    public var showTimeline: Bool?
    /// 閉じている、タスク詳細の見出し
    public var collapsedSections: Set<String>?
    /// 閉じている、ツリーの行
    public var collapsedRows: Set<String>?

    public init() {}

    init(_ yaml: YAMLMapping) {
        showTimeline = yaml["showTimeline"].flatMap(Bool.init)
        collapsedSections = Self.names(yaml[node: "collapsedSections"])
        collapsedRows = Self.names(yaml[node: "collapsedRows"])
    }

    private static func names(_ node: Node?) -> Set<String>? {
        guard case .sequence(let sequence)? = node else { return nil }
        return Set(sequence.compactMap(\.string))
    }

    /// 変わった項目だけを書き、ほかの値は残す。
    func write(to yaml: inout YAMLMapping, from old: LayoutConfiguration) {
        func list(_ names: Set<String>?) -> Node? {
            names.map { .sequence(Node.Sequence($0.sorted().map(YAMLMapping.scalar), Tag(.seq), $0.isEmpty ? .flow : .block)) }
        }
        if showTimeline != old.showTimeline { yaml[node: "showTimeline"] = showTimeline.map { YAMLMapping.plain(String($0)) } }
        if collapsedSections != old.collapsedSections { yaml[node: "collapsedSections"] = list(collapsedSections) }
        if collapsedRows != old.collapsedRows { yaml[node: "collapsedRows"] = list(collapsedRows) }
    }
}

/// 画面の見た目。知らない値は既定とみなし、新しい版が書いた設定でも読めるようにする。
public struct AppearanceConfiguration: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable { case system, light, dark }
    /// 配色。`standard` はmacOSの標準色、`custom` は `colors` に書いた色。
    public enum Theme: String, CaseIterable, Sendable {
        case standard, sepia, ocean, forest
        case latte = "catppuccin-latte", frappe = "catppuccin-frappe", macchiato = "catppuccin-macchiato", mocha = "catppuccin-mocha"
        case custom
    }
    /// ボタンと、ツリーで選択中の行の色。`system` は配色かmacOSの設定に従う。`custom` の配色では使わない。
    public enum Accent: String, CaseIterable, Sendable { case system, blue, purple, pink, red, orange, yellow, green, gray }

    public var mode = Mode.system
    public var theme = Theme.standard
    public var accent = Accent.system
    /// 自分で指定した色。ほかの配色を選んでいる間も残す。
    public var colors: ThemePalette?

    public init() {}

    init(_ yaml: YAMLMapping) {
        mode = yaml["mode"].flatMap(Mode.init) ?? .system
        theme = yaml["theme"].flatMap(Theme.init) ?? .standard
        accent = yaml["accent"].flatMap(Accent.init) ?? .system
        if case .mapping(let colors)? = yaml[node: "colors"] { self.colors = ThemePalette(YAMLMapping(colors)) }
    }

    /// 変わった項目だけを書き、ほかの値は残す。
    func write(to yaml: inout YAMLMapping, from old: AppearanceConfiguration) {
        if mode != old.mode { yaml[node: "mode"] = YAMLMapping.plain(mode.rawValue) }
        if theme != old.theme { yaml[node: "theme"] = YAMLMapping.plain(theme.rawValue) }
        if accent != old.accent { yaml[node: "accent"] = YAMLMapping.plain(accent.rawValue) }
        if colors != old.colors { yaml[node: "colors"] = colors.map { .mapping($0.yaml.node) } }
    }
}

/// Mac間で共有する設定(`config.yaml`)。
public struct Configuration: Equatable, Sendable {
    public var showToddEvents = true
    public var dayStartHour = 4
    /// チャットで使うAI
    public var agent = ChatAgent.claude
    /// AIの端末に使うプラグインのID。書かれていなければ、同梱のhc版を使う。
    public var terminal: String?
    public var appearance = AppearanceConfiguration()
    public var layout = LayoutConfiguration()
    /// ツリーに表示する順のグループ
    public var groups = BuiltInGroup.allCases.map { GroupDefinition(id: .builtIn($0), name: $0.displayName) }
    /// 追加した種類。組み込みの種類は含まない。
    public var customTypes: [TypeDefinition] = []
    /// オーナーが並べ替えた、タイムラインのタブのID(`todd` かプラグインのID)。並べ替えていなければ空。
    /// このMacにないプラグインや、表示していないタブのIDも、位置を保つために残す。
    public var timelineTabs: [String] = []

    /// 設定を書いたプラグイン。キーはプラグインのID。
    public var plugins: [String: PluginConfiguration] = [:]

    public init() {}

    public var types: [TypeDefinition] { TypeDefinition.builtIn + customTypes }

    /// 表示するタブを並べた順。`shown` は表示するタブのIDを既定の順で渡す。保存した順にないものは末尾に置く。
    public static func ordered(_ shown: [String], by order: [String]) -> [String] {
        let saved = order.filter(shown.contains)
        return saved + shown.filter { !saved.contains($0) }
    }

    /// タブを `target` の位置へ動かす。右へ動かすと `target` の後ろに、左へ動かすと前に入る。
    public mutating func moveTimelineTab(_ id: String, to target: String, shown: [String]) {
        var tabs = timelineTabs + shown.filter { !timelineTabs.contains($0) }
        guard id != target, let source = tabs.firstIndex(of: id), let destination = tabs.firstIndex(of: target) else { return }
        tabs.insert(tabs.remove(at: source), at: destination)
        timelineTabs = tabs
    }

    /// 名前か識別子でグループを探す。名前の大文字と小文字は区別しない。
    public func group(named name: String) -> GroupDefinition? {
        groups.first { $0.id.identifier == name }
            ?? groups.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    init(_ yaml: YAMLMapping) throws {
        if let raw = yaml["showToddEvents"] {
            guard let value = Bool(raw) else { throw ToddError(.failed, "showToddEvents は true か false で指定してください") }
            showToddEvents = value
        }
        if let hour = yaml["dayStartHour"] {
            guard let value = Int(hour), (0...23).contains(value) else {
                throw ToddError(.failed, "config.yamlの dayStartHour は0から23の整数で指定してください: \(hour)")
            }
            dayStartHour = value
        }
        if let agent = yaml["agent"] {
            guard let value = ChatAgent(rawValue: agent) else {
                throw ToddError(.failed, "config.yamlの agent は claude か codex で指定してください: \(agent)")
            }
            self.agent = value
        }
        terminal = yaml["terminal"]
        if case .mapping(let appearance)? = yaml[node: "appearance"] { self.appearance = AppearanceConfiguration(YAMLMapping(appearance)) }
        if case .mapping(let layout)? = yaml[node: "layout"] { self.layout = LayoutConfiguration(YAMLMapping(layout)) }
        if let plugins = yaml[node: "plugins"] {
            for entry in try Self.entries(plugins, key: "plugins") {
                guard let id = entry["id"] else { throw ToddError(.failed, "config.yamlの plugins に id がありません") }
                var plugin = PluginConfiguration()
                if let enabled = entry["enabled"] {
                    guard let value = Bool(enabled) else { throw ToddError(.failed, "config.yamlのプラグイン \(id) の enabled は true か false で指定してください") }
                    plugin.enabled = value
                }
                if case .mapping(let settings)? = entry[node: "settings"] {
                    for (key, value) in settings {
                        if let key = key.string, case .scalar(let value) = value { plugin.settings[key] = value.string }
                    }
                }
                self.plugins[id] = plugin
            }
        }
        if case .sequence(let tabs)? = yaml[node: "timelineTabs"] {
            // 手で書いて重なったIDは、先のものを使う。
            for id in tabs.compactMap(\.string) where !timelineTabs.contains(id) { timelineTabs.append(id) }
        }
        if let groups = yaml[node: "groups"] {
            self.groups = try Self.readGroups(groups)
        }
        if let types = yaml[node: "types"] {
            customTypes = try Self.entries(types, key: "types").map { entry in
                guard let id = entry["id"], let name = entry["name"] else {
                    throw ToddError(.failed, "config.yamlの types には id と name が必要です")
                }
                return TypeDefinition(id: id, name: name, icon: entry["icon"] ?? "circle")
            }.filter { custom in !TypeDefinition.builtIn.contains { $0.id == custom.id } }
        }
    }

    /// 変わった項目だけを書き込み、ほかの項目は残す。
    func write(to yaml: inout YAMLMapping, from old: Configuration) {
        if showToddEvents != old.showToddEvents {
            yaml[node: "showToddEvents"] = YAMLMapping.plain(String(showToddEvents))
        }
        if dayStartHour != old.dayStartHour {
            yaml[node: "dayStartHour"] = YAMLMapping.plain(String(dayStartHour))
        }
        if agent != old.agent {
            yaml[node: "agent"] = YAMLMapping.plain(agent.rawValue)
        }
        if terminal != old.terminal { yaml["terminal"] = terminal }
        func update(_ key: String, _ write: (inout YAMLMapping) -> Void) {
            var content = YAMLMapping()
            if case .mapping(let current)? = yaml[node: key] { content = YAMLMapping(current) }
            write(&content)
            yaml[node: key] = .mapping(content.node)
        }
        if appearance != old.appearance { update("appearance") { appearance.write(to: &$0, from: old.appearance) } }
        if layout != old.layout { update("layout") { layout.write(to: &$0, from: old.layout) } }
        if groups != old.groups {
            yaml[node: "groups"] = Self.sequence(groups.map { group in
                switch group.id {
                case .builtIn(let builtIn): [("id", builtIn.rawValue)]
                case .custom(let id): [("id", id), ("name", group.name)]
                }
            })
        }
        if plugins != old.plugins {
            yaml[node: "plugins"] = .sequence(Node.Sequence(plugins.sorted { $0.key < $1.key }.map { id, plugin in
                var entry = [(Node("id"), YAMLMapping.scalar(id))]
                if let enabled = plugin.enabled { entry.append((Node("enabled"), YAMLMapping.plain(String(enabled)))) }
                if !plugin.settings.isEmpty {
                    let settings = plugin.settings.sorted { $0.key < $1.key }.map { (Node($0.key), YAMLMapping.scalar($0.value)) }
                    entry.append((Node("settings"), .mapping(Node.Mapping(settings, Tag(.map), .block))))
                }
                return .mapping(Node.Mapping(entry, Tag(.map), .block))
            }, Tag(.seq), .block))
        }
        if timelineTabs != old.timelineTabs {
            yaml[node: "timelineTabs"] = .sequence(Node.Sequence(timelineTabs.map(YAMLMapping.scalar), Tag(.seq), .block))
        }
        if customTypes != old.customTypes {
            yaml[node: "types"] = Self.sequence(customTypes.map {
                [("id", $0.id), ("name", $0.name), ("icon", $0.icon)]
            })
        }
    }

    private static func readGroups(_ node: Node) throws -> [GroupDefinition] {
        var groups: [GroupDefinition] = []
        for entry in try entries(node, key: "groups") {
            guard let id = entry["id"] else { throw ToddError(.failed, "config.yamlの groups に id がありません") }
            let group: GroupDefinition
            if let builtIn = BuiltInGroup(rawValue: id) {
                group = GroupDefinition(id: .builtIn(builtIn), name: builtIn.displayName)
            } else {
                guard let name = entry["name"] else {
                    throw ToddError(.failed, "config.yamlのグループ \(id) に name がありません")
                }
                group = GroupDefinition(id: .custom(id), name: name)
            }
            if !groups.contains(where: { $0.id == group.id }) { groups.append(group) }
        }
        // 組み込みグループは消せないので、書かれていなければ補う。
        for builtIn in BuiltInGroup.allCases where !groups.contains(where: { $0.id == .builtIn(builtIn) }) {
            groups.append(GroupDefinition(id: .builtIn(builtIn), name: builtIn.displayName))
        }
        return groups
    }

    private static func entries(_ node: Node, key: String) throws -> [YAMLMapping] {
        guard case .sequence(let sequence) = node else {
            throw ToddError(.failed, "config.yamlの \(key) はリストで指定してください")
        }
        return try sequence.map {
            guard case .mapping(let mapping) = $0 else {
                throw ToddError(.failed, "config.yamlの \(key) の要素を読み取れません")
            }
            return YAMLMapping(mapping)
        }
    }

    private static func sequence(_ entries: [[(String, String)]]) -> Node {
        .sequence(Node.Sequence(entries.map { entry in
            .mapping(Node.Mapping(entry.map { (Node($0.0), YAMLMapping.scalar($0.1)) }, Tag(.map), .block))
        }, Tag(.seq), .block))
    }
}
