import ArgumentParser
import Foundation
import ToddCore

struct WorkspaceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workspace", abstract: "タスクの作業場の操作", subcommands: [List.self, Start.self, Open.self, Clean.self]
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "このMacにある作業場の一覧")
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable { let task: String, path: String, repository: String? }

        func run() throws {
            let context = try Context()
            let items = try context.runtime(ChatStore(paths: context.store.paths)).workspaces.all().sorted { $0.key < $1.key }
                .map { Item(task: $0.key, path: $0.value.path, repository: $0.value.repository) }
            try output.write(items, text: items.map { "\($0.task.suffix(8))  \($0.path)" }.joined(separator: "\n"))
        }
    }

    /// 作業場はアプリが作る。CLIは依頼だけを記録するので、書き込みを制限されたAIからも使える。
    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "専用の作業場を作り、そこで別のAIに作業させる")
        @Argument(help: "タスク") var task: String
        @Option(help: "作業対象のリポジトリ。タスクにも記録する。このMacで初めて使うものは、TODDのStartボタンから選ぶ") var repository: String?
        @Flag(help: "リポジトリを使わず、タスク用のフォルダで作業する") var noRepository = false
        @Option(help: "使うAI(claude、codex)。省略すると設定に従う") var agent: ChatAgent?
        @Option(help: "モデル(sonnet、opusなど)。Claude Codeの既定は\(AgentCommand.defaultModel)") var model: String?
        @Option(help: "考える量(\(AgentCommand.efforts.joined(separator: "、")))。Claude Codeの既定は\(AgentCommand.defaultEffort)") var effort: String?
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if repository != nil, noRepository { throw ValidationError("--repository と --no-repository は同時に指定できません") }
        }

        func run() throws {
            let context = try Context(), store = context.store
            let id = try context.openTask(task)
            try AgentCommand.validate(model: model, effort: effort)
            let chats = try runningChats(context)
            if try context.runtime(chats).workspaces.all()[id] == nil {
                let name = try repository.map(RepositoryApprovals.abbreviate) ?? (noRepository ? nil : store.snapshot()[id]?.repository)
                guard name != nil || noRepository else {
                    throw ToddError(.confirmationRequired, "リポジトリが未設定です。--repository <場所> か --no-repository を指定してください")
                }
                if let name, try RepositoryApprovals(paths: store.paths).path(of: name) == nil {
                    throw ToddError(.confirmationRequired, "このMacで初めて使うリポジトリは、オーナーがTODDのStartボタンから選んでください: \(name)")
                }
                try store.edit(id, .init(repository: name ?? ""))
            }
            let tab = TabOutput(try chats.startWork(id, agent: agent ?? store.configuration().agent, model: model, effort: effort))
            try output.write(tab, text: tab.line)
        }
    }

    struct Open: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作業のタブを前面に出す")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context(), chats = try runningChats(context), id = try context.id(task)
            guard let tab = try chats.tabs().first(where: { $0.kind == .work && $0.task == id }) else {
                throw ToddError(.notFound, "このタスクの作業は始まっていません")
            }
            try chats.requestFocus(tab.id)
        }
    }

    struct Clean: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "AIを止めて作業場を消す。未コミットの変更があれば中止する。ブランチは残す")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context()
            try context.runtime(ChatStore(paths: context.store.paths)).clean(context.id(task))
        }
    }
}

extension Context {
    func runtime(_ chats: ChatStore) -> ChatRuntime {
        let cli = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).path
        return ChatRuntime(tasks: store, chats: chats, cli: cli, environment: ProcessInfo.processInfo.environment)
    }
}
