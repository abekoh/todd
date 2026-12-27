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
/// 有効かどうかは、AIや別の端末が書き換えられるここではなく、`PluginApprovals` に記録する。
public struct PluginConfiguration: Equatable, Sendable {
    public var settings: [String: String]

    public init(settings: [String: String] = [:]) { self.settings = settings }
}

/// Mac間で共有する設定(`config.yaml`)。
public struct Configuration: Equatable, Sendable {
    public var dayStartHour = 4
    /// チャットで使うAI
    public var agent = ChatAgent.claude
    /// ツリーに表示する順のグループ
    public var groups = BuiltInGroup.allCases.map { GroupDefinition(id: .builtIn($0), name: $0.displayName) }
    /// 追加した種類。組み込みの種類は含まない。
    public var customTypes: [TypeDefinition] = []

    /// 設定を書いたプラグイン。キーはプラグインのID。
    public var plugins: [String: PluginConfiguration] = [:]

    public init() {}

    public var types: [TypeDefinition] { TypeDefinition.builtIn + customTypes }

    /// 名前か識別子でグループを探す。名前の大文字と小文字は区別しない。
    public func group(named name: String) -> GroupDefinition? {
        groups.first { $0.id.identifier == name }
            ?? groups.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    init(_ yaml: YAMLMapping) throws {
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
        if let plugins = yaml[node: "plugins"] {
            for entry in try Self.entries(plugins, key: "plugins") {
                guard let id = entry["id"] else { throw ToddError(.failed, "config.yamlの plugins に id がありません") }
                var plugin = PluginConfiguration()
                if case .mapping(let settings)? = entry[node: "settings"] {
                    for (key, value) in settings {
                        if let key = key.string, case .scalar(let value) = value { plugin.settings[key] = value.string }
                    }
                }
                self.plugins[id] = plugin
            }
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
        if dayStartHour != old.dayStartHour {
            yaml[node: "dayStartHour"] = YAMLMapping.plain(String(dayStartHour))
        }
        if agent != old.agent {
            yaml[node: "agent"] = YAMLMapping.plain(agent.rawValue)
        }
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
                if !plugin.settings.isEmpty {
                    let settings = plugin.settings.sorted { $0.key < $1.key }.map { (Node($0.key), YAMLMapping.scalar($0.value)) }
                    entry.append((Node("settings"), .mapping(Node.Mapping(settings, Tag(.map), .block))))
                }
                return .mapping(Node.Mapping(entry, Tag(.map), .block))
            }, Tag(.seq), .block))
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
