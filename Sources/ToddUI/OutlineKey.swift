import Foundation
import ToddCore

/// ツリーの行を識別する値。再読み込みの前後で同じ行を対応づける。
enum OutlineKey: Hashable, Sendable {
    case group(GroupID)
    /// Doneの下の完了日
    case day(LocalDate)
    case task(String)

    /// 開閉の状態を保存するときの文字列
    var storageKey: String {
        switch self {
        case .group(let group): "group:\(group.identifier)"
        case .day(let date): "day:\(date)"
        case .task(let id): "task:\(id)"
        }
    }
}

/// ドラッグしたタスクを落としたときの操作。落とせない場所なら作れない。
struct DropPlan: Equatable {
    enum Destination: Equatable {
        case group(GroupID)
        case parent(String)
    }

    enum Position: Equatable {
        case last
        case before(String)
    }

    let destination: Destination
    let position: Position

    /// - Parameter index: 落とす行の子の中での位置。`nil` なら行そのものの上。
    init?(dragging id: String, onto target: OutlineKey, at index: Int?, in snapshot: TaskSnapshot, tree: [GroupNode]) {
        guard let item = snapshot[id], !item.isDone else { return nil }
        let siblings: [String]
        switch target {
        case .group(let group):
            guard group != .builtIn(.done), let node = tree.first(where: { $0.group.id == group }) else { return nil }
            destination = .group(group)
            siblings = node.tasks.map(\.item.id)
        case .task(let parent):
            guard parent != id, let parentItem = snapshot[parent], !parentItem.isDone,
                  snapshot.parent(of: parentItem) == nil, parentItem.parent == nil, snapshot.subtasks(of: id).isEmpty
            else { return nil }
            destination = .parent(parent)
            siblings = snapshot.subtasks(of: parent).map(\.id)
        case .day:
            return nil
        }
        let next = index.flatMap { siblings.dropFirst($0).first { $0 != id } }
        position = next.map(Position.before) ?? .last
    }
}
