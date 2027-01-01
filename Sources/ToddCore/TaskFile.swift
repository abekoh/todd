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
            update("github", \.github) { $0.isEmpty ? nil : .sequence(Node.Sequence($0.map(YAMLMapping.scalar), Tag(.seq), .block)) }
            update("outputs", \.outputs) { $0.isEmpty ? nil : Self.node($0, keeping: frontmatter[node: "outputs"]) }
            update("registeredAt", \.registeredAt) { YAMLMapping.plain(Timestamp.format($0)) }
            update("doneAt", \.doneAt) { $0.map { YAMLMapping.plain(Timestamp.format($0)) } }
            parsedItem = newValue
        }
    }

    func serialized() throws -> String {
        "---\n" + (try frontmatter.serialized()) + "---\n" + body.text
    }

    // MARK: frontmatterの編集

    /// TODDが管理し、画面から直接は変えられない項目。書き換えると、タスクや作業場を見失う。
    public static let managedKeys = ["id", "parent", "order", "workspaces", "registeredAt", "deletedAt"]

    /// ファイルに書かれている、`---` で挟まれた部分。
    static func frontmatterText(of text: String) -> String {
        let lines = text.replacing("\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        guard let end = lines.dropFirst().firstIndex(of: "---") else { return "" }
        return lines[1..<end].joined(separator: "\n")
    }

    /// 編集したfrontmatterのうち、`base` から変わった項目だけを取り込む。ほかで同時に変わった項目は残す。
    mutating func applyFrontmatter(_ text: String, base: String) throws {
        let mine = try YAMLMapping(parsing: text), base = try YAMLMapping(parsing: base)
        let changed = (base.keys + mine.keys.filter { !base.keys.contains($0) }).filter { base[node: $0] != mine[node: $0] }
        let managed = changed.filter(Self.managedKeys.contains)
        guard managed.isEmpty else {
            throw ToddError(.invalidInput, "TODDが管理する項目は変えられません: \(managed.joined(separator: "、"))")
        }
        var result = frontmatter
        for key in changed { result[node: key] = mine[node: key] }
        let item = try Self.readItem(result)
        if changed.contains("github"), let invalid = item.github.first(where: { GitHubLink.normalized($0) == nil }) {
            throw ToddError(.invalidInput, "githubには、IssueかPRのURLを書いてください: \(invalid)")
        }
        if changed.contains("outputs") { for output in item.outputs { _ = try WorkOutput.validURL(output.url) } }
        if item.group == StoredGroup.scheduled, item.scheduledOn == nil {
            throw ToddError(.invalidInput, "groupがscheduledのときは、scheduledOnに日付が要ります")
        }
        if item.isDone, item.waiting != nil { throw ToddError(.invalidInput, "完了したタスクは待ち状態にできません") }
        (frontmatter, parsedItem) = (result, item)
    }

    private static func readGitHub(_ yaml: YAMLMapping) throws -> [String] {
        switch yaml[node: "github"] {
        case nil: return []
        case .scalar?: return yaml["github"].map { [$0] } ?? []
        case .sequence(let sequence)?:
            return try sequence.map {
                guard case .scalar(let scalar) = $0 else { throw ToddError(.failed, "frontmatterの github の要素を読み取れません") }
                return scalar.string
            }
        default: throw ToddError(.failed, "frontmatterの github はリストで指定してください")
        }
    }

    private static func readOutputs(_ yaml: YAMLMapping) throws -> [WorkOutput] {
        switch yaml[node: "outputs"] {
        case nil: return []
        case .scalar? where yaml["outputs"] == nil: return []
        case .sequence(let sequence)?:
            return try sequence.map {
                guard case .mapping(let mapping) = $0, case let entry = YAMLMapping(mapping), let url = entry["url"] else {
                    throw ToddError(.failed, "frontmatterの outputs の要素を読み取れません")
                }
                let confirmedAt = try entry["confirmedAt"].map { text in
                    guard let date = Timestamp.parse(text) else { throw ToddError(.failed, "frontmatterの confirmedAt を読み取れません: \(text)") }
                    return date
                }
                return WorkOutput(url: url, title: entry["title"] ?? url, repository: entry["repository"], confirmedAt: confirmedAt)
            }
        default: throw ToddError(.failed, "frontmatterの outputs はリストで指定してください")
        }
    }

    /// 同じURLの要素に書かれた、TODDが知らない項目を残す。
    private static func node(_ outputs: [WorkOutput], keeping old: Node?) -> Node {
        let known = mappings(old)
        return .sequence(Node.Sequence(outputs.map { output in
            var yaml = known.first { $0["url"] == output.url } ?? YAMLMapping()
            yaml["url"] = output.url
            yaml["title"] = output.title
            yaml["repository"] = output.repository
            yaml[node: "confirmedAt"] = output.confirmedAt.map { YAMLMapping.plain(Timestamp.format($0)) }
            return .mapping(yaml.node)
        }, Tag(.seq), .block))
    }

    private static func mappings(_ node: Node?) -> [YAMLMapping] {
        guard case .sequence(let sequence)? = node else { return [] }
        return sequence.compactMap { if case .mapping(let mapping) = $0 { YAMLMapping(mapping) } else { nil } }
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
        let known = mappings(old)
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
            github: try readGitHub(yaml),
            outputs: try readOutputs(yaml),
            registeredAt: registeredAt,
            doneAt: try optional("doneAt", Timestamp.parse)
        )
    }
}
