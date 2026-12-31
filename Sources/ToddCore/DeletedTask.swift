import Foundation

/// ゴミ箱にあるタスク。
public struct DeletedTask: Equatable, Identifiable, Sendable {
    public let item: TaskItem
    /// 削除日時。ないか読めなければ `nil` で、自動では消さない。
    public let deletedAt: Date?
    public let body: TaskBody

    public var id: String { item.id }

    /// タスクと、ゴミ箱にあるそのサブタスク。親を最後に並べる。タスクがゴミ箱になければ空になる。
    static func family(_ id: String, in tasks: [DeletedTask]) -> [DeletedTask] {
        guard let task = tasks.first(where: { $0.id == id }) else { return [] }
        return tasks.filter { $0.item.parent == id && $0.id != id } + [task]
    }
}

/// ゴミ箱の表示上の親子。
public struct TrashNode: Equatable, Sendable {
    public let task: DeletedTask
    public let subtasks: [DeletedTask]

    /// 親と同時に削除したサブタスクは親の下に、単独で削除したサブタスクは直下に置く。新しく削除したものを上にする。
    public static func tree(of tasks: [DeletedTask]) -> [TrashNode] {
        let byID = Dictionary(tasks.map { ($0.id, $0) }) { first, _ in first }
        func parent(of task: DeletedTask) -> String? {
            guard let id = task.item.parent, id != task.id, let parent = byID[id], parent.item.parent == nil,
                  parent.deletedAt == task.deletedAt else { return nil }
            return id
        }
        let children = Dictionary(grouping: tasks.filter { parent(of: $0) != nil }, by: { parent(of: $0)! })
        return tasks.filter { parent(of: $0) == nil }
            .sorted { ($0.deletedAt ?? .distantPast, $0.id) > ($1.deletedAt ?? .distantPast, $1.id) }
            .map { task in TrashNode(task: task, subtasks: (children[task.id] ?? []).sorted { TaskItem.precedes($0.item, $1.item) }) }
    }
}
