import Foundation

/// プラグインに渡すタスクの内容。
public struct PluginTask: Codable, Equatable, Sendable {
    public struct Link: Codable, Equatable, Sendable {
        public let url: String
        public let title: String
    }

    public let id: String
    public let title: String
    public let type: String
    public let group: String
    public let groupName: String
    public let parent: String?
    public let waiting: WaitingState?
    public let done: Bool
    public let scheduledOn: String?
    public let registeredAt: Date
    public let doneAt: Date?
    public let github: [String]
    public let links: [Link]
    /// Context、Goal、Status、Next Action。一覧をまとめて渡すときは省く。
    public var sections: [String: String]?
    /// frontmatterの専用キー。渡すときに、そのプラグインのものに絞る。
    public var data: [String: JSONValue]

    init(_ file: TaskFile, _ snapshot: TaskSnapshot) {
        let item = file.item
        let group = snapshot.group(of: item)
        id = item.id
        title = item.title
        type = item.type
        self.group = group.identifier
        groupName = snapshot.configuration.groups.first { $0.id == group }?.name ?? group.identifier
        parent = item.parent
        waiting = item.waiting
        done = item.isDone
        scheduledOn = item.scheduledOn?.description
        registeredAt = item.registeredAt
        doneAt = item.doneAt
        github = item.github
        links = file.body.referenceLinks.compactMap { link in link.url.map { Link(url: $0.absoluteString, title: link.title) } }
        sections = Dictionary(uniqueKeysWithValues: [FixedSection.context, .goal, .status, .nextAction].map { ($0.rawValue, file.body.section($0) ?? "") })
        data = Dictionary(uniqueKeysWithValues: file.frontmatter.keys.filter { !Plugin.reservedKeys.contains($0) }.compactMap { key in
            file.frontmatter[node: key].map { (key, JSONValue($0)) }
        })
    }

    private init(sample date: Date) {
        id = "01900000-0000-7000-8000-000000000000"
        (title, type, group, groupName) = ("確認用のタスク", TypeDefinition.other, "today", "Today")
        (parent, waiting, done, scheduledOn, registeredAt, doneAt) = (nil, nil, false, nil, date, nil)
        (github, links, sections, data) = ([], [], nil, [:])
    }

    /// `todd plugin check` で渡すもの
    static func sample(now: Date) -> PluginTask { PluginTask(sample: now) }

    /// ほかのプラグインの専用キーは渡さない。
    func limited(to plugin: Plugin) -> PluginTask {
        var task = self
        task.data = data.filter { plugin.dataKeys.contains($0.key) }
        return task
    }
}

/// ボタンを押した場所の内容
public struct PluginContext: Sendable {
    public struct Note: Encodable, Equatable, Sendable {
        public let title: String
        public let text: String

        public init(title: String, text: String) { (self.title, self.text) = (title, text) }
    }

    public struct Daily: Encodable, Equatable, Sendable {
        public let date: String
        public let text: String

        public init(date: LocalDate, text: String) { (self.date, self.text) = (date.description, text) }
    }

    public var task: PluginTask?
    public var note: Note?
    public var daily: Daily?

    public init(task: PluginTask? = nil, note: Note? = nil, daily: Daily? = nil) { (self.task, self.note, self.daily) = (task, note, daily) }
}

/// プラグインがタスクに書いてほしいこと。TODDが書く。
public struct PluginChange: Decodable, Equatable, Sendable {
    public struct Link: Decodable, Equatable, Sendable {
        let url: String
        let title: String?
    }

    var frontmatter: [String: JSONValue]?
    var links: [Link]?
    var logs: [String]?
}

/// ボタンの結果として、オーナーに見せるもの
public struct PluginOutcome: Codable, Equatable, Sendable {
    public var message: String?
    public var url: String?
    /// チャットを始めるための依頼文。タスクとNoteのボタンだけで使う。
    public var prompt: String?

    var cleaned: PluginOutcome {
        PluginOutcome(
            message: message.map { TimelineStore.plain($0, limit: 2000) }.flatMap { $0.isEmpty ? nil : $0 },
            url: url.flatMap(URL.init(string:)).flatMap { ExternalLink.isAllowed($0) ? $0.absoluteString : nil },
            prompt: prompt.map { TimelineStore.plain($0, limit: 10_000) }.flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}

/// 動的な選択肢の1つ。文字列だけでも書ける。
public struct PluginChoice: Decodable, Equatable, Sendable, Identifiable {
    public let value: String
    public let label: String
    public var id: String { value }

    private enum Key: String, CodingKey { case value, label }

    public init(from decoder: any Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            (value, label) = (text, text)
        } else {
            let container = try decoder.container(keyedBy: Key.self)
            value = try container.decode(String.self, forKey: .value)
            label = try container.decodeIfPresent(String.self, forKey: .label) ?? value
        }
    }

    public init(value: String, label: String) { (self.value, self.label) = (value, label) }
}

/// タスクの詳細の欄と、ツリーの行に出すもの
public struct PluginDisplay: Codable, Equatable, Sendable {
    public struct Row: Codable, Equatable, Sendable {
        public var label: String?
        public var text: String
        public var url: String?
    }

    public var badge: String?
    public var rows: [Row]?

    var cleaned: PluginDisplay {
        let badge = badge.map { TimelineStore.singleLine($0, limit: 20) }.flatMap { $0.isEmpty ? nil : $0 }
        let rows = (rows ?? []).prefix(20).map { row in
            Row(
                label: row.label.map { TimelineStore.singleLine($0, limit: 40) }, text: TimelineStore.plain(row.text, limit: 500),
                url: row.url.flatMap(URL.init(string:)).flatMap { ExternalLink.isAllowed($0) ? $0.absoluteString : nil }
            )
        }
        return PluginDisplay(badge: badge, rows: rows.isEmpty ? nil : Array(rows))
    }

    var isEmpty: Bool { badge == nil && rows == nil }
}
