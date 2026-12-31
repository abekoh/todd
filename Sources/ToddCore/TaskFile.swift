import Foundation
import Yams

/// タスク1件のMarkdownファイル。
public struct TaskFile {
    var frontmatter: YAMLMapping
    public var body: TaskBody

    init(item: TaskItem, body: TaskBody) {
        frontmatter = YAMLMapping()
        self.body = body
        self.item = item
    }

    init(parsing text: String) throws {
        var text = text.replacing("\r\n", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else {
            throw ToddError(.failed, "frontmatterがありません")
        }
        frontmatter = try YAMLMapping(parsing: lines[1..<end].joined(separator: "\n"))
        body = TaskBody(lines[(end + 1)...].joined(separator: "\n"))
        parsedItem = try Self.readItem(frontmatter)
    }

    private var parsedItem: TaskItem!

    /// メタ情報。書き換えると、変わった項目だけがfrontmatterに反映される。
    public var item: TaskItem {
        get { parsedItem }
        set {
            let old = parsedItem
            func update<Value: Equatable>(_ key: String, _ path: KeyPath<TaskItem, Value>, _ node: (Value) -> Node?) {
                let value = newValue[keyPath: path]
                if old.map({ $0[keyPath: path] }) != value { frontmatter[node: key] = node(value) }
            }
            update("id", \.id) { YAMLMapping.scalar($0) }
            update("title", \.title) { YAMLMapping.scalar($0) }
            update("type", \.type) { YAMLMapping.scalar($0) }
            update("parent", \.parent) { $0.map(YAMLMapping.scalar) }
            update("group", \.group) { $0.map(YAMLMapping.scalar) }
            update("scheduledOn", \.scheduledOn) { $0.map { YAMLMapping.plain($0.description) } }
            update("order", \.order) { YAMLMapping.scalar($0) }
            update("waiting", \.waiting) { $0.map { YAMLMapping.scalar($0.rawValue) } }
            update("workspaces", \.workspaces) { $0.isEmpty ? nil : Self.node($0, keeping: frontmatter[node: "workspaces"]) }
            update("registeredAt", \.registeredAt) { YAMLMapping.plain(Timestamp.format($0)) }
            update("doneAt", \.doneAt) { $0.map { YAMLMapping.plain(Timestamp.format($0)) } }
            parsedItem = newValue
        }
    }

    func serialized() throws -> String {
        "---\n" + (try frontmatter.serialized()) + "---\n" + body.text
    }

    private static func readWorkspaces(_ yaml: YAMLMapping) throws -> [TaskWorkspace] {
        switch yaml[node: "workspaces"] {
        case nil: return []
        case .scalar? where yaml["workspaces"] == nil: return []
        case .sequence(let sequence)?:
            return try sequence.map {
                guard case .mapping(let mapping) = $0 else { throw ToddError(.failed, "frontmatterの workspaces の要素を読み取れません") }
                return read(YAMLMapping(mapping))
            }
        default: throw ToddError(.failed, "frontmatterの workspaces はリストで指定してください")
        }
    }

    private static func read(_ yaml: YAMLMapping) -> TaskWorkspace {
        var workspace = TaskWorkspace()
        for key in TaskWorkspace.keys { workspace[keyPath: key.path] = yaml[key.name] }
        return workspace
    }

    /// 同じリポジトリの要素に書かれた、TODDが知らない項目を残す。
    private static func node(_ workspaces: [TaskWorkspace], keeping old: Node?) -> Node {
        var known: [YAMLMapping] = []
        if case .sequence(let sequence)? = old {
            known = sequence.compactMap { if case .mapping(let mapping) = $0 { YAMLMapping(mapping) } else { nil } }
        }
        return .sequence(Node.Sequence(workspaces.map { workspace in
            var yaml = known.first { read($0).repository == workspace.repository } ?? YAMLMapping()
            for key in TaskWorkspace.keys where yaml[key.name] != workspace[keyPath: key.path] { yaml[key.name] = workspace[keyPath: key.path] }
            return .mapping(yaml.node)
        }, Tag(.seq), .block))
    }

    private static func readItem(_ yaml: YAMLMapping) throws -> TaskItem {
        func required(_ key: String) throws -> String {
            guard let value = yaml[key] else { throw ToddError(.failed, "frontmatterに \(key) がありません") }
            return value
        }
        func optional<Value>(_ key: String, _ parse: (String) -> Value?) throws -> Value? {
            guard let string = yaml[key] else { return nil }
            guard let value = parse(string) else {
                throw ToddError(.failed, "frontmatterの \(key) を読み取れません: \(string)")
            }
            return value
        }
        let id = try required("id")
        guard UUIDv7.isValid(id) else { throw ToddError(.failed, "frontmatterの id がUUIDv7ではありません: \(id)") }
        guard let registeredAt = try optional("registeredAt", Timestamp.parse) else {
            throw ToddError(.failed, "frontmatterに registeredAt がありません")
        }
        return TaskItem(
            id: id,
            title: try required("title"),
            type: yaml["type"] ?? TypeDefinition.other,
            parent: yaml["parent"],
            group: yaml["group"],
            scheduledOn: try optional("scheduledOn") { LocalDate($0) },
            order: yaml["order"] ?? "a0",
            waiting: try optional("waiting") { WaitingState(rawValue: $0) },
            workspaces: try readWorkspaces(yaml),
            registeredAt: registeredAt,
            doneAt: try optional("doneAt", Timestamp.parse)
        )
    }
}
