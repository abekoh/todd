import ArgumentParser
import Foundation
import ToddCore

struct WorkspaceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workspace", abstract: "タスクの作業場の操作",
        subcommands: [List.self, Locate.self, Set.self, Unset.self, Start.self, Open.self, Finish.self, Clean.self]
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "このMacにある作業場の一覧")
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable { let task: String, path: String, repository: String? }

        func run() throws {
            let items = try Context().workspaces.all().sorted { $0.key < $1.key }
                .flatMap { task, workspaces in workspaces.map { Item(task: task, path: $0.path, repository: $0.repository) } }
            try output.write(items, text: items.map { "\($0.task.suffix(8))  \($0.path)" }.joined(separator: "\n"))
        }
    }

    struct Locate: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "フォルダがどのタスクの作業場にあるかを調べる",
            discussion: "上のフォルダへ \(Integrations.markerName) を探し、タスクの記録と合うものだけを返します。見つからないフォルダは出力しません。"
        )
        @Argument(help: "フォルダ。複数指定できる") var folders: [String]
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable { let folder: String, task: String, title: String, done: Bool }

        func run() throws {
            let owners = try Context().workspaces.owners(of: folders)
            let items = folders.compactMap { folder in owners[folder].map { Item(folder: folder, task: $0.id, title: $0.title, done: $0.isDone) } }
            try output.write(items, text: items.map { "\($0.task.suffix(8))  \($0.title)  \($0.folder)" }.joined(separator: "\n"))
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作業するリポジトリとブランチをタスクに記録する。作業は始めない")
        @Argument(help: "タスク") var task: String
        @Option(help: "リポジトリ(github.com/example/app、または一意に決まる末尾)") var repository: String
        @Option(help: "ブランチの名前。省略すると、作業を始めるときに決まる") var branch: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let item = try context.store.setWorkspace(context.id(task), repository: context.repositories.resolve(repository), branch: branch)
            try output.write(item.workspaces, text: item.workspaces.map(\.line).joined(separator: "\n"))
        }
    }

    struct Unset: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "リポジトリの記録をタスクから消す。このMacにworktreeがあれば中止する")
        @Argument(help: "タスク") var task: String
        @Option(help: "リポジトリ") var repository: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context(), id = try context.id(task)
            let recorded = try context.store.snapshot()[id]?.workspaces.repositories ?? []
            guard let name = recorded.first(where: { $0 == repository }) ?? recorded.first(where: { $0.hasSuffix("/" + repository) }) else {
                throw ToddError(.notFound, "このタスクの作業場にないリポジトリです: \(repository)")
            }
            try context.workspaces.forget(id, repository: name)
            let workspaces = try context.store.snapshot()[id]?.workspaces ?? []
            try output.write(workspaces, text: workspaces.map(\.line).joined(separator: "\n"))
        }
    }

    /// 作業場はアプリが作る。CLIは依頼だけを記録するので、書き込みを制限されたAIからも使える。
    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "専用の作業場を作り、そこで別のAIに作業させる。リポジトリが複数あれば、それぞれで始める")
        @Argument(help: "タスク") var task: String
        @Option(help: "作業するリポジトリ。タスクにも記録する。複数回指定できる。省略すると、記録したものすべて") var repository: [String] = []
        @Option(help: "ブランチの名前。--repository で指定したものに使う") var branch: String?
        @Flag(help: "リポジトリを使わず、タスク用のフォルダで作業する") var noRepository = false
        @Option(help: "使うAI(claude、codex)。省略すると設定に従う") var agent: ChatAgent?
        @Option(help: "モデル(sonnet、opus、Codexのモデル名など)。省略すると、AI自身の設定に従う") var model: String?
        @Option(help: "考える量。Claude Codeは\(AgentCommand.efforts.joined(separator: "、"))、Codexはモデルが対応する値(ultraなど)。省略すると、AI自身の設定に従う") var effort: String?
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if !repository.isEmpty, noRepository { throw ValidationError("--repository と --no-repository は同時に指定できません") }
            if branch != nil, repository.isEmpty { throw ValidationError("--branch は --repository と一緒に指定してください") }
        }

        func run() throws {
            let context = try Context(), store = context.store
            let id = try context.openTask(task)
            // effortに指定できる値はAIごとに違うので、先にAIを決める。何かを記録する前に確かめる。
            let agent = try agent ?? store.configuration().agent
            try AgentCommand.validate(agent, model: model, effort: effort)
            let chats = try runningChats(context)
            let targets: [String?]
            if noRepository {
                targets = [nil]
            } else {
                let recorded = try store.snapshot()[id]?.workspaces ?? []
                let names = try repository.isEmpty ? recorded.repositories : repository.map(context.repositories.resolve)
                let hasFolder = try context.workspaces.all()[id]?.contains { $0.repository == nil } == true || recorded.contains { $0.folder != nil }
                guard !names.isEmpty || hasFolder else {
                    throw ToddError(.confirmationRequired, "リポジトリが未設定です。--repository <リポジトリ> か --no-repository を指定してください")
                }
                let known = names.isEmpty ? [:] : try context.repositories.all()
                if let missing = names.first(where: { known[$0] == nil }) {
                    throw ToddError(.confirmationRequired, "このMacにないリポジトリは、オーナーがTODDのStartボタンから取得してください: \(missing)")
                }
                if !repository.isEmpty { for name in names { try store.setWorkspace(id, repository: name, branch: branch) } }
                targets = names.isEmpty ? [nil] : names
            }
            let tabs = try targets.map { TabOutput(try chats.startWork(id, repository: $0, agent: agent, model: model, effort: effort, focus: false)) }
            try output.write(tabs, text: tabs.map(\.line).joined(separator: "\n"))
        }
    }

    struct Open: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作業のAIの端末を、外のアプリ(Herdr.appなど)で開く")
        @Argument(help: "タスク") var task: String
        @Option(help: "リポジトリ。省略すると、最後に始めたもの") var repository: String?

        func run() throws {
            let context = try Context(), chats = try runningChats(context), id = try context.id(task)
            let tabs = try chats.tabs().filter { $0.kind == .work && $0.task == id }
            guard let tab = tabs.last(where: { tab in
                repository.map { tab.repository == $0 || tab.repository?.hasSuffix("/" + $0) == true } ?? true
            }) else {
                throw ToddError(.notFound, "このタスクの作業は始まっていません")
            }
            try chats.requestFocus(tab.id)
        }
    }

    struct Clean: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "AIを止めて、タスクのworktreeをまとめて消す。未コミットの変更があれば中止する。ブランチとフォルダは残す")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context()
            try context.runtime(ChatStore(paths: context.store.paths)).clean(context.id(task))
        }
    }
}

struct RepositoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "repository", abstract: "ghqで管理しているリポジトリの索引", subcommands: [List.self, Get.self, Refresh.self]
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "概要と利用技術の一覧。どこで作業するかを決めるために使う")
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable {
            let repository: String, summary: String?, technologies: [String], note: String?
            /// このMacでの場所。なければ `nil`
            let path: String?
        }

        func run() throws {
            let context = try Context()
            let entries = try context.index.entries(), known = Dictionary(entries.map { ($0.repository, $0) }) { first, _ in first }
            // 索引にまだないものも選べるようにする。
            let local = try context.repositories.all()
            let items = Swift.Set(known.keys).union(local.keys).sorted().map { name in
                Item(
                    repository: name, summary: known[name]?.summary, technologies: known[name]?.technologies ?? [], note: known[name]?.note,
                    path: local[name]
                )
            }
            try output.write(items, text: items.map { item in
                "\(item.repository)\(item.path == nil ? "(このMacにない)" : "")\(item.summary.map { "\n  \($0)" } ?? "")\(item.note.map { "\n  メモ: \($0)" } ?? "")"
            }.joined(separator: "\n"))
        }
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "URLのリポジトリを ghq get で取得し、場所を返す", discussion: "このMacにあれば、取得せずに場所だけを返します。"
        )
        @Argument(help: "リポジトリのURL(HTTPSかSSH)") var url: String
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable { let repository: String, path: String }

        func run() throws {
            let found = try Context().repositories.get(url)
            try output.write(Item(repository: found.repository, path: found.path), text: "\(found.repository)\n\(found.path)")
        }
    }

    struct Refresh: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "索引を更新する", discussion: "新しいものと変わったものを、Claude Codeに要約させます。READMEや依存の定義の抜粋を送ります。"
        )
        @Flag(help: "変わっていないものも要約し直す") var all = false
        @OptionGroup var output: OutputOptions

        private struct Report: Encodable { let updated: [String], failures: [String: String] }

        func run() throws {
            let result = try Context().index.refresh(all: all) { done, total in
                if total > 0 { Output.standardError("\(done)/\(total)") }
            }
            let failures = result.failures.sorted { $0.key < $1.key }.map { "失敗: \($0.key): \($0.value)" }
            try output.write(
                Report(updated: result.updated, failures: result.failures),
                text: (["\(result.updated.count)件を更新しました"] + failures).joined(separator: "\n")
            )
            if !failures.isEmpty { throw ExitCode(1) }
        }
    }
}

extension Context {
    var workspaces: Workspaces { Workspaces(tasks: store, environment: ProcessInfo.processInfo.environment) }
    /// 進み具合を書いた時点の、作業場の内容を覚える。書き込みは済んでいるので、失敗しても知らせるだけにする。
    func reported(_ task: String) {
        let environment = ProcessInfo.processInfo.environment
        do {
            try WorkReports(tasks: store, chats: ChatStore(paths: store.paths), environment: environment)
                .reported(task, tab: environment["TODD_TAB_ID"], folder: FileManager.default.currentDirectoryPath)
        } catch {
            Output.standardError("作業場の内容を記録できませんでした: \(error)")
        }
    }

    var index: RepositoryIndex { RepositoryIndex(paths: store.paths, environment: ProcessInfo.processInfo.environment) }

    func runtime(_ chats: ChatStore) -> ChatRuntime {
        let cli = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).path
        return ChatRuntime(tasks: store, chats: chats, cli: cli, environment: ProcessInfo.processInfo.environment)
    }
}
