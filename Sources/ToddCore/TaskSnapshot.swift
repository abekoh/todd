import Foundation

public struct TaskNode: Equatable, Sendable {
    public let item: TaskItem
    public let subtasks: [TaskItem]
}

public struct GroupNode: Equatable, Sendable {
    public struct Day: Equatable, Sendable {
        public let date: LocalDate
        public let tasks: [TaskNode]
    }

    public let group: GroupDefinition
    /// TodayとTomorrowが指す日付
    public let date: LocalDate?
    /// Doneでは空。代わりに `days` を使う。
    public let tasks: [TaskNode]
    /// Doneの、完了した日ごとのタスク
    public let days: [Day]
}

/// ある時点のすべてのタスク。保存された値から、表示上のグループと親子関係を決める。
public struct TaskSnapshot: Sendable {
    public let configuration: Configuration
    public let today: LocalDate
    private let boundary: DayBoundary
    private let items: [String: TaskItem]
    private let children: [String: [TaskItem]]

    init(items: [TaskItem], configuration: Configuration, now: Date, timeZone: TimeZone) {
        self.configuration = configuration
        boundary = DayBoundary(startHour: configuration.dayStartHour, timeZone: timeZone)
        today = boundary.day(of: now)
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        self.items = byID
        children = Dictionary(grouping: items.filter { Self.validParent(of: $0, in: byID) != nil }, by: { $0.parent! })
            .mapValues { $0.sorted(by: TaskItem.precedes) }
    }

    public var allItems: [TaskItem] { Array(items.values) }

    public subscript(id: String) -> TaskItem? { items[id] }

    public func subtasks(of id: String) -> [TaskItem] { children[id] ?? [] }

    /// 親。親のファイルがないか、親もサブタスクなら `nil` を返し、最上位のタスクとして扱う。
    public func parent(of item: TaskItem) -> TaskItem? { Self.validParent(of: item, in: items) }

    private static func validParent(of item: TaskItem, in items: [String: TaskItem]) -> TaskItem? {
        guard let id = item.parent, id != item.id, let parent = items[id], parent.parent == nil else { return nil }
        return parent
    }

    /// 表示上のグループ。サブタスクは親に従う。
    public func group(of item: TaskItem) -> GroupID {
        let root = parent(of: item) ?? item
        return root.isDone ? .builtIn(.done) : openGroup(of: root)
    }

    /// 完了していないとみなしたときのグループ
    private func openGroup(of item: TaskItem) -> GroupID {
        switch item.group {
        case StoredGroup.draft:
            return .builtIn(.draft)
        case StoredGroup.scheduled:
            guard let date = item.scheduledOn else { return .builtIn(.later) }
            return .builtIn(date <= today ? .today : .tomorrow)
        case let id?:
            // 設定がまだ同期されていないか、消されたグループのタスクは、見失わないようにLaterに出す。
            let custom = GroupID.custom(id)
            return configuration.groups.contains { $0.id == custom } ? custom : .builtIn(.later)
        case nil:
            return .builtIn(.later)
        }
    }

    /// 完了した日。日付の切り替え時刻より前に終えたものは前日になる。
    public func doneOn(_ item: TaskItem) -> LocalDate? { item.doneAt.map(boundary.day(of:)) }

    /// グループに直接置かれている未完了のタスクを、並び順で返す。
    func openTasks(in group: GroupID) -> [TaskItem] {
        items.values
            .filter { !$0.isDone && parent(of: $0) == nil && openGroup(of: $0) == group }
            .sorted(by: TaskItem.precedes)
    }

    public func date(of group: GroupID) -> LocalDate? {
        switch group {
        case .builtIn(.today): today
        case .builtIn(.tomorrow): today.adding(days: 1)
        default: nil
        }
    }

    public func tree() -> [GroupNode] {
        configuration.groups.map { group in
            guard group.id == .builtIn(.done) else {
                return GroupNode(group: group, date: date(of: group.id), tasks: openTasks(in: group.id).map(node), days: [])
            }
            let done = items.values.filter { $0.isDone && parent(of: $0) == nil }
            let days = Dictionary(grouping: done) { doneOn($0)! }
                .map { date, items in
                    GroupNode.Day(date: date, tasks: items.sorted { ($0.doneAt!, $0.id) < ($1.doneAt!, $1.id) }.map(node))
                }
                .sorted { $0.date < $1.date }
            return GroupNode(group: group, date: nil, tasks: [], days: days)
        }
    }

    private func node(_ item: TaskItem) -> TaskNode {
        TaskNode(item: item, subtasks: subtasks(of: item.id))
    }

    /// IDの全体か、一意に決まる末尾の文字でタスクを探す。
    public func resolve(_ reference: String) throws -> TaskItem {
        try Self.resolve(reference, in: allItems)
    }

    static func resolve(_ reference: String, in items: [TaskItem]) throws -> TaskItem {
        let reference = reference.lowercased()
        if let item = items.first(where: { $0.id == reference }) { return item }
        guard reference.count >= 4 else {
            throw ToddError(.invalidInput, "タスクのIDは末尾4文字以上で指定してください: \(reference)")
        }
        let matches = items.filter { $0.id.hasSuffix(reference) }.sorted { $0.id < $1.id }
        switch matches.count {
        case 0: throw ToddError(.notFound, "タスクが見つかりません: \(reference)")
        case 1: return matches[0]
        default:
            let list = matches.map { "\($0.id) \($0.title)" }.joined(separator: "\n")
            throw ToddError(.invalidInput, "複数のタスクが当てはまります。IDを長く指定してください\n\(list)")
        }
    }
}
