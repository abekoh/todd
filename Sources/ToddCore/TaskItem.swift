import Foundation

public enum WaitingState: String, Codable, CaseIterable, Sendable {
    case ai, others, owner
}

/// タスクまたはサブタスクのメタ情報。
public struct TaskItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var type: String
    public var parent: String?
    /// frontmatterに保存された値。表示上のグループは日付と完了状態からも決まるため、`TaskSnapshot` で求める。
    public var group: String?
    public var scheduledOn: LocalDate?
    public var order: String
    public var waiting: WaitingState?
    public var workspaces: [TaskWorkspace] = []
    /// このタスクで進めるGitHubのIssueとPRのURL。参考にするだけのものは、Linksに書く。
    public var github: [String] = []
    /// PR以外の成果物
    public var outputs: [WorkOutput] = []
    public var registeredAt: Date
    public var doneAt: Date?

    public var isDone: Bool { doneAt != nil }

    /// 並び順。値が同じならIDの順とする。
    static func precedes(_ lhs: TaskItem, _ rhs: TaskItem) -> Bool {
        lhs.order == rhs.order ? lhs.id < rhs.id : OrderKey.precedes(lhs.order, rhs.order)
    }
}

/// `group` に保存する値のうち、組み込みのもの。
enum StoredGroup {
    static let draft = "draft"
    static let scheduled = "scheduled"
    static let later = "later"
}
