import ArgumentParser
import Foundation
import ToddCore

struct TaskCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "task",
        abstract: "タスクの操作",
        subcommands: [
            List.self, Show.self, Add.self, Edit.self, Section.self, Move.self, Done.self,
            Reopen.self, Wait.self, Link.self, Delete.self, Restore.self,
        ]
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "一覧。指定がなければ、完了していないタスクを表示する"
        )

        @Option(help: "グループの名前かID") var group: String?
        @Option(help: "待ち状態: ai、others、owner") var waiting: String?
        @Option(help: "指定した日に完了したタスク(YYYY-MM-DD)") var doneOn: LocalDate?
        @Flag(help: "完了したタスクも含める") var all = false
        @Flag(help: "ゴミ箱にあるタスク") var deleted = false
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if let waiting, WaitingState(rawValue: waiting) == nil {
                throw ValidationError("--waiting には ai、others、owner のどれかを指定してください")
            }
            if doneOn != nil, group != nil { throw ValidationError("--done-on と --group は同時に指定できません") }
            if deleted, group != nil || waiting != nil || doneOn != nil || all {
                throw ValidationError("--deleted は、ほかの条件と同時に指定できません")
            }
        }

        func run() throws {
            let context = try Context()
            let snapshot = try context.store.snapshot()
            if deleted {
                let items = try context.store.deletedTasks()
                struct Deleted: Encodable { let id: String, title: String, parent: String? }
                return try output.write(
                    items.map { Deleted(id: $0.id, title: $0.title, parent: $0.parent) },
                    text: items.map(\.line).joined(separator: "\n")
                )
            }

            let selected = try group.map { try context.group($0, snapshot) }
            let wanted = waiting.flatMap(WaitingState.init)
            var items: [TaskItem] = []
            var lines: [String] = []

            func append(_ nodes: [TaskNode], under heading: String) {
                var section: [String] = []
                for node in nodes {
                    let subtasks = node.subtasks.filter { wanted == nil || $0.waiting == wanted }
                    let matches = wanted == nil || node.item.waiting == wanted
                    guard matches || !subtasks.isEmpty else { continue }
                    // 条件に合うサブタスクがあれば、位置が分かるように文字の出力にだけ親を残す。
                    items += (matches ? [node.item] : []) + subtasks
                    section += ["  " + node.item.line] + subtasks.map { "    " + $0.line }
                }
                if !section.isEmpty { lines += [heading] + section }
            }

            for node in snapshot.tree() {
                if node.group.id == .builtIn(.done) {
                    guard all || doneOn != nil || selected == node.group.id else { continue }
                    for day in node.days where doneOn == nil || day.date == doneOn {
                        append(day.tasks, under: "\(node.group.name) (\(day.date))")
                    }
                } else if doneOn == nil, selected == nil || selected == node.group.id {
                    append(node.tasks, under: node.group.name + (node.date.map { " (\($0))" } ?? ""))
                }
            }
            try output.write(
                items.map { TaskOutput($0, snapshot, context.store) },
                text: lines.joined(separator: "\n")
            )
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "メタ情報と本文")

        @Argument(help: "タスク") var task: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let snapshot = try context.store.snapshot()
            try TaskDetail.write(try context.resolve(task, snapshot), snapshot, context.store, output)
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作成。グループの指定がなければDraftに入る")

        @Option(help: "タイトル") var title: String
        @Option(help: "グループの名前かID") var group: String?
        @Option(help: "サブタスクにする場合の親") var parent: String?
        @Option(help: "種類") var type: String = TypeDefinition.other
        @Option(help: "作業対象のリポジトリ(github.com/example/app、または一意に決まる末尾)。複数回指定できる") var repository: [String] = []
        @Option(help: "本文の全体を読むファイル。- で標準入力") var bodyFile: String?
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if group != nil, parent != nil { throw ValidationError("--group と --parent は同時に指定できません") }
        }

        func run() throws {
            let context = try Context()
            let snapshot = try context.store.snapshot()
            let destination: TaskStore.Destination = if let parent {
                .parent(try context.resolve(parent, snapshot).id)
            } else {
                .group(try group.map { try context.group($0, snapshot) } ?? .builtIn(.draft))
            }
            context.warnIfUnknown(type: type, snapshot)
            let repositories = try repository.map(context.repositories.resolve)
            let item = try context.store.add(
                title: title, to: destination, type: type, workspaces: repositories.map { TaskWorkspace(repository: $0) },
                body: try bodyFile.map { TaskBody(try readInput($0)) } ?? .template
            )
            try context.write(item, output)
        }
    }

    struct Edit: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "変更",
            discussion: "固定項目の1つだけを変えるときは、ほかの人の変更を消さないように task section を使ってください。"
        )

        @Argument(help: "タスク") var task: String
        @Option(help: "タイトル") var title: String?
        @Option(help: "種類") var type: String?
        @Option(help: "本文の全体を読むファイル。- で標準入力") var bodyFile: String?
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if title == nil, type == nil, bodyFile == nil {
                throw ValidationError("変更する項目を指定してください")
            }
        }

        func run() throws {
            let context = try Context()
            let snapshot = try context.store.snapshot()
            context.warnIfUnknown(type: type, snapshot)
            let item = try context.store.edit(
                try context.resolve(task, snapshot).id,
                .init(title: title, type: type, body: try bodyFile.map(readInput))
            )
            try context.write(item, output)
        }
    }

    struct Section: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "固定項目の1つを置き換えるか、追記する")

        @Argument(help: "タスク") var task: String
        @Argument(help: "項目: 背景、ゴール、状況、Next Action、参考リンク、ログ") var section: FixedSection
        @Flag(help: "置き換えずに追記する") var append = false
        @Option(help: "状況のうち、このリポジトリの1行だけを置き換える") var repository: String?
        @Option(help: "内容を読むファイル。- で標準入力") var bodyFile: String
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if repository != nil, section != .situation || append { throw ValidationError("--repository は、状況の置き換えにだけ使えます") }
        }

        func run() throws {
            let context = try Context()
            let id = try context.id(task)
            if let repository {
                return try context.write(try context.store.setStatus(id, of: repository, to: try readInput(bodyFile)), output)
            }
            try context.write(
                try context.store.setSection(id, section, to: try readInput(bodyFile), append: append), output
            )
        }
    }

    struct Move: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "移動と並べ替え")

        @Argument(help: "タスク") var task: String
        @Option(help: "移動先のグループの名前かID") var group: String?
        @Option(help: "サブタスクにする場合の親") var parent: String?
        @Option(help: "このタスクの直前に置く") var before: String?
        @Option(help: "このタスクの直後に置く") var after: String?
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if group != nil, parent != nil { throw ValidationError("--group と --parent は同時に指定できません") }
            if before != nil, after != nil { throw ValidationError("--before と --after は同時に指定できません") }
            if group == nil, parent == nil, before == nil, after == nil {
                throw ValidationError("移動先を指定してください")
            }
        }

        func run() throws {
            let context = try Context()
            let snapshot = try context.store.snapshot()
            let destination: TaskStore.Destination? = if let parent {
                .parent(try context.resolve(parent, snapshot).id)
            } else {
                try group.map { .group(try context.group($0, snapshot)) }
            }
            let position: TaskStore.Position = if let before {
                .before(try context.resolve(before, snapshot).id)
            } else if let after {
                .after(try context.resolve(after, snapshot).id)
            } else {
                .last
            }
            try context.write(
                try context.store.move(try context.resolve(task, snapshot).id, to: destination, at: position), output
            )
        }
    }

    struct Done: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "完了にする")

        @Argument(help: "タスク") var task: String
        @Flag(help: "未完了のサブタスクも完了にする") var withSubtasks = false
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let id = try context.id(task)
            do {
                try context.write(try context.store.complete(id, includingSubtasks: withSubtasks), output)
            } catch let error as ToddError where error.code == .confirmationRequired {
                throw ToddError(error.code, error.message + "\nまとめて完了にするには --with-subtasks を付けてください")
            }
        }
    }

    struct Reopen: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "完了を取り消す")

        @Argument(help: "タスク") var task: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            try context.write(try context.store.reopen(try context.id(task)), output)
        }
    }

    struct Wait: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "待ち状態を変える")

        enum State: String, ExpressibleByArgument, CaseIterable { case ai, others, owner, none }

        @Argument(help: "タスク") var task: String
        @Argument(help: "待ち状態") var state: State
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let id = try context.id(task)
            try context.write(try context.store.setWaiting(id, WaitingState(rawValue: state.rawValue)), output)
        }
    }

    struct Link: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "参考リンクを追加する")

        @Argument(help: "タスク") var task: String
        @Option(help: "URL") var url: String
        @Option(help: "リンクの表示名") var title: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            try context.write(try context.store.addLink(try context.id(task), url: url, title: title), output)
        }
    }

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "サブタスクとともにゴミ箱へ移す")

        @Argument(help: "タスク") var task: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let snapshot = try context.store.snapshot()
            let item = try context.resolve(task, snapshot)
            let deleted = [item] + snapshot.subtasks(of: item.id)
            try context.store.delete(item.id)
            struct Result: Encodable { let deleted: [String] }
            try output.write(
                Result(deleted: deleted.map(\.id)),
                text: deleted.map { "削除しました: \($0.line)" }.joined(separator: "\n")
            )
        }
    }

    struct Restore: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "ゴミ箱から元に戻す")

        @Argument(help: "タスクのID、または末尾4文字以上") var task: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            try context.write(try context.store.restore(task), output)
        }
    }
}

enum TaskDetail {
    private struct Detail: Encodable {
        let task: TaskOutput
        let subtasks: [TaskOutput]
        let backlinks: [String]
        let body: String
    }

    static func write(_ item: TaskItem, _ snapshot: TaskSnapshot, _ store: TaskStore, _ output: OutputOptions) throws {
        let task = TaskOutput(item, snapshot, store)
        let subtasks = snapshot.subtasks(of: item.id)
        let body = try store.body(of: item.id).text
        var lines = ["\(item.title)", "ID: \(item.id)", "種類: \(item.type)", "グループ: \(task.groupName)"]
        if let parent = snapshot.parent(of: item) { lines.append("親: \(parent.line)") }
        if let waiting = item.waiting { lines.append("待ち状態: \(waiting.label)") }
        if !item.workspaces.isEmpty { lines += ["作業場:"] + item.workspaces.map { "  " + $0.line } }
        if let doneOn = task.doneOn { lines.append("完了日: \(doneOn)") }
        if !subtasks.isEmpty { lines += ["サブタスク:"] + subtasks.map { "  " + $0.line } }
        try output.write(
            Detail(
                task: task, subtasks: subtasks.map { TaskOutput($0, snapshot, store) },
                backlinks: try store.backlinks(to: item.id), body: body
            ),
            text: lines.joined(separator: "\n") + "\n\n" + body
        )
    }
}
