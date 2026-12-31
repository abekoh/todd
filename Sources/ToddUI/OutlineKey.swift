import Foundation
import ToddCore

/// ツリーの行を識別する値。再読み込みの前後で同じ行を対応づける。
enum OutlineKey: Hashable, Sendable {
    case group(GroupID)
    /// Doneの下の完了日
    case day(LocalDate)
    case task(String)
    case trash
    /// ゴミ箱の中のタスク
    case trashed(String)

    /// 開閉の状態を保存するときの文字列
    var storageKey: String {
        switch self {
        case .group(let group): "group:\(group.identifier)"
        case .day(let date): "day:\(date)"
        case .task(let id): "task:\(id)"
        // ゴミ箱は初めから閉じておくので、開いたことを覚える。
        case .trash: "trash:open"
        case .trashed(let id): "trashed:\(id)"
        }
    }
}

/// ドラッグしたタスクを落としたときの操作。落とせない場所なら作れない。
struct DropPlan: Equatable {
    enum Destination: Equatable {
        case group(GroupID)
        case parent(String)
        /// 削除する
        case trash
    }

    enum Position: Equatable {
        case last
        case before(String)
    }

    let destination: Destination
    let position: Position
    /// ゴミ箱から元に戻してから移すか
    let restores: Bool

    /// - Parameter index: 落とす行の子の中での位置。`nil` なら行そのものの上。
    init?(dragging id: String, onto target: OutlineKey, at index: Int?, in snapshot: TaskSnapshot, tree: [GroupNode], trash: [DeletedTask] = []) {
        let live = snapshot[id]
        // ゴミ箱の中の行の上も、ゴミ箱に落としたとみなす。完了したタスクも削除できる。
        switch target {
        case .trash, .trashed:
            guard live != nil else { return nil }
            (destination, position, restores) = (.trash, .last, false)
            return
        case .group, .day, .task:
            break
        }
        guard let item = live ?? trash.first(where: { $0.id == id })?.item, !item.isDone else { return nil }
        restores = live == nil
        // 親がないか完了していると、元に戻せない。
        if restores, let parent = item.parent, snapshot[parent]?.isDone != false { return nil }
        let siblings: [String]
        switch target {
        case .group(let group):
            guard group != .builtIn(.done), let node = tree.first(where: { $0.group.id == group }) else { return nil }
            destination = .group(group)
            siblings = node.tasks.map(\.item.id)
        case .task(let parent):
            guard !restores, parent != id, let parentItem = snapshot[parent], !parentItem.isDone,
                  snapshot.parent(of: parentItem) == nil, parentItem.parent == nil, snapshot.subtasks(of: id).isEmpty
            else { return nil }
            destination = .parent(parent)
            siblings = snapshot.subtasks(of: parent).map(\.id)
        case .day, .trash, .trashed:
            return nil
        }
        let next = index.flatMap { siblings.dropFirst($0).first { $0 != id } }
        position = next.map(Position.before) ?? .last
    }
}
