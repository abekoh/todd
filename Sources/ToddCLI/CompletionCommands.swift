import ArgumentParser
import Foundation
import ToddCore

extension TaskCommand {
    struct Deliverable: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "output", abstract: "PR以外の成果物の登録と確認", subcommands: [List.self, Add.self, Confirm.self, Remove.self]
        )

        struct List: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "登録した成果物の一覧")
            @Argument(help: "タスク") var task: String
            @OptionGroup var output: OutputOptions

            func run() throws {
                let context = try Context()
                let outputs = try context.resolve(task, try context.store.snapshot()).outputs
                try output.write(outputs, text: outputs.map(\.line).joined(separator: "\n"))
            }
        }

        struct Add: ParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "オーナーに確認してもらう成果物を登録する",
                discussion: "文書や公開したページなど、PR以外のURLに使います。PRは task github add で、参考にした資料は task link で加えてください。同じURLをもう一度登録すると、中身が変わったものとして、確認をやり直してもらいます。"
            )
            @Argument(help: "タスク") var task: String
            @Option(help: "成果物のURL") var url: String
            @Option(help: "成果物の題名") var title: String
            @OptionGroup var output: OutputOptions

            func run() throws {
                let context = try Context()
                let repository = try currentTab.flatMap(ChatStore(paths: context.store.paths).tab)?.repository
                try context.write(try context.store.addOutput(try context.id(task), url: url, title: title, repository: repository), output)
            }
        }

        struct Confirm: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "成果物を確認済みにし、作業のAIに伝える。オーナーだけが使える")
            @Argument(help: "タスク") var task: String
            @Option(help: "成果物のURL") var url: String
            @OptionGroup var output: OutputOptions

            func run() throws {
                let context = try Context()
                try context.write(try context.store.confirmOutput(try context.id(task), url: url), output)
            }
        }

        struct Remove: ParsableCommand {
            static let configuration = CommandConfiguration(abstract: "成果物の登録を外す")
            @Argument(help: "タスク") var task: String
            @Option(help: "成果物のURL") var url: String
            @OptionGroup var output: OutputOptions

            func run() throws {
                let context = try Context()
                try context.write(try context.store.removeOutput(try context.id(task), url: url), output)
            }
        }
    }
}

extension WorkOutput {
    var line: String { "\(isConfirmed ? "確認済み" : "未確認")  \(title)  \(url)" }
}

extension WorkspaceCommand {
    struct Finish: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "作業の完了を宣言する。TODDが始めた作業のAIが使う",
            discussion: "タスクは完了になりません。作業のAIが全員宣言すると完了の候補になり、オーナーが完了にします。AIがまた動き出すと、宣言は取り消されます。"
        )
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context(), id = try context.id(task)
            guard let currentTab else { throw ToddError(.failed, "完了を宣言できるのは、TODDが始めた作業のAIだけです") }
            try ChatStore(paths: context.store.paths).finish(.work, tab: currentTab, task: id)
        }
    }
}

/// Herdrのmodなど、TODDの外の画面から使う。
struct CompletionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "completion", abstract: "完了の候補の確認と、完了の画面", subcommands: [Show.self, Open.self]
    )

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "完了の候補かどうかと、PR、成果物、作業のAIの状態",
            discussion: "PRの状態は、TODDが最後に調べたものです。--refresh を付けると、ghで調べ直します。"
        )
        @Argument(help: "タスク") var task: String
        @Flag(help: "PRの状態をghで調べ直す") var refresh = false
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable {
            struct Pull: Encodable { let url: String, state: String, isDraft: Bool?, checkedAt: Date?, error: String? }
            struct Output: Encodable { let url: String, title: String, confirmed: Bool }
            struct Agent: Encodable { let repository: String?, declared: Bool?, working: Bool }
            let id: String, title: String, done: Bool, isCandidate: Bool
            let pullRequests: [Pull], outputs: [Output], agents: [Agent]
        }

        func run() throws {
            let context = try Context(), chats = try ChatStore(paths: context.store.paths)
            let item = try context.resolve(task, try context.store.snapshot())
            var errors: [String: String] = [:]
            if refresh {
                let runtime = context.runtime(chats)
                for url in PullRequests.urls(of: item) {
                    do { _ = try runtime.checkPullRequest(url) } catch { errors[url] = (error as? ToddError)?.message ?? "\(error)" }
                }
            }
            let status = CompletionStatus(item, tabs: try chats.tabs(), sessions: try chats.sessions(), pulls: try chats.pullRequests())
            let result = Item(
                id: item.id, title: item.title, done: item.isDone, isCandidate: status.isCandidate,
                pullRequests: status.pulls.map {
                    .init(url: $0.url, state: $0.last?.state.rawValue ?? "unknown", isDraft: $0.last?.isDraft, checkedAt: $0.last?.checkedAt, error: errors[$0.url])
                },
                outputs: status.outputs.map { .init(url: $0.url, title: $0.title, confirmed: $0.isConfirmed) },
                agents: status.agents.map { .init(repository: $0.repository, declared: $0.hasDeclared, working: $0.isWorking) }
            )
            let lines = [item.title, status.isCandidate ? "完了の候補" : "完了の候補ではない"]
                + result.pullRequests.map { "PR  \($0.state)  \($0.url)\($0.error.map { " (\($0))" } ?? "")" } + status.outputs.map(\.line)
            try output.write(result, text: lines.joined(separator: "\n"))
        }
    }

    struct Open: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "TODDを前面に出し、タスクの完了の画面を開く。オーナーの操作から使う")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context(), id = try context.openTask(task)
            try AppBundle.open(context) { try context.store.requestCompletion(id) }
        }
    }
}

/// この `todd` を同梱しているアプリ
enum AppBundle {
    /// アプリへの頼みごとを記録してから、前面に出す。
    static func open(_ context: Context, _ request: () throws -> Void) throws {
        // アプリの外でビルドした `todd` からは、どのアプリを開くか決められない。
        if url == nil { _ = try runningChats(context) }
        try request()
        guard let url else { return }
        // 裏にあるアプリが自分で前面に出ることは、macOSが断ることがあるので、開く操作として頼む。
        let process = try Process.run(URL(filePath: "/usr/bin/open"), arguments: [url.path])
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ToddError(.failed, "TODDを開けません: \(url.path)") }
    }

    private static var url: URL? {
        let path = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let bundle = path.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return bundle.pathExtension == "app" ? bundle : nil
    }
}
