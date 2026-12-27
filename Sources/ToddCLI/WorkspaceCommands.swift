import ArgumentParser
import Foundation
import ToddCore

struct WorkspaceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workspace", abstract: "herdrの作業場の操作",
        subcommands: [List.self, Start.self, Open.self, Clean.self, Report.self]
    )

    private struct Description: Encodable {
        let task: String, path: String, repository: String?

        init(_ workspace: Workspace) {
            (task, path, repository) = (workspace.task, workspace.path, workspace.repository)
        }
        var line: String { "\(task.suffix(8))  \(path)" }
    }

    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    private static func write(_ id: String, _ workspaces: WorkspaceStore, _ output: OutputOptions) throws {
        guard let description = try workspaces.workspace(of: id).map(Description.init) else { return }
        try output.write(description, text: description.line)
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "このMacにある作業場の一覧")
        @OptionGroup var output: OutputOptions

        func run() throws {
            let all = try WorkspaceStore(tasks: Context().store).all().map(Description.init)
            try output.write(all, text: all.map(\.line).joined(separator: "\n"))
        }
    }

    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作業場を作り、AIに作業を依頼する")
        @Argument(help: "タスク") var task: String
        @Option(help: "作業対象のリポジトリ。タスクに記録し、このMacで使うことを認める") var repository: String?
        @Flag(help: "リポジトリを使わず、タスク用のフォルダで作業する") var noRepository = false
        @Option(help: "使うAI(claude、codex)。省略すると設定に従う") var agent: ChatAgent?
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if repository != nil, noRepository { throw ValidationError("--repository と --no-repository は同時に指定できません") }
        }

        func run() throws {
            let context = try Context(), store = context.store
            let id = try context.openTask(task)
            let workspaces = try WorkspaceStore(tasks: store)
            if try workspaces.workspace(of: id) == nil {
                let approvals = RepositoryApprovals(paths: store.paths)
                if let repository {
                    let name = RepositoryApprovals.abbreviate(repository)
                    if try approvals.path(of: name) == nil {
                        guard WorkspaceCommand.environment["TODD_TAB_ID"] == nil else {
                            throw ToddError(.confirmationRequired, "このMacで初めて使うリポジトリは、オーナーがTODDのStartボタンから選んでください")
                        }
                        try approvals.approve(name, at: repository)
                    }
                    try store.edit(id, .init(repository: name))
                } else if noRepository {
                    try store.edit(id, .init(repository: ""))
                } else if try store.snapshot()[id]?.repository == nil {
                    throw ToddError(.confirmationRequired, "リポジトリが未設定です。--repository <場所> か --no-repository を指定してください")
                }
            }
            let cli = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).path
            try workspaces.start(id, agent: agent ?? store.configuration().agent, cli: cli, environment: WorkspaceCommand.environment)
            try WorkspaceCommand.write(id, workspaces, output)
        }
    }

    struct Open: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作業場をherdrで開く")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context()
            try WorkspaceStore(tasks: context.store).open(context.id(task), environment: WorkspaceCommand.environment)
        }
    }

    struct Clean: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作業場を片付ける。未コミットの変更があれば中止する。ブランチは残す")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context()
            try WorkspaceStore(tasks: context.store).clean(context.id(task), environment: WorkspaceCommand.environment)
        }
    }

    /// 作業場のAIには、確認なしで使わせる。ほかのファイルを読む手段にならないように、標準入力だけから受け取る。
    struct Report: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "進み具合を標準入力から受け取り、固定項目に書く。作業場のAIが使う")
        @Argument(help: "タスク") var task: String
        @Argument(help: "項目") var section: FixedSection
        @Flag(help: "置き換えずに追記する") var append = false
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let id = try context.openTask(task)
            guard try WorkspaceStore(tasks: context.store).workspace(of: id) != nil else {
                throw ToddError(.notFound, "このタスクの作業場がありません")
            }
            try context.write(try context.store.setSection(id, section, to: try readInput("-"), append: append), output)
        }
    }
}
