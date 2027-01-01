import ArgumentParser
import Foundation
import ToddCore

struct TabOutput: Encodable {
    let id: String, kind: ChatTab.Kind, agent: ChatAgent, model: String?, effort: String?, task: String?, repository: String?
    let finished: Bool, failed: Bool, needsPermission: Bool

    init(_ tab: ChatTab) {
        (id, kind, agent, model, effort, task, repository) = (tab.id, tab.kind, tab.agent, tab.model, tab.effort, tab.task, tab.repository)
        (finished, failed, needsPermission) = (tab.isFinished, tab.hasFailed, tab.needsPermission)
    }

    var line: String {
        let state = failed ? " [失敗]" : needsPermission ? " [許可待ち]" : finished ? " [終了]" : ""
        return "\(id.suffix(8))  \(kind.rawValue) \(agent.rawValue)\(task.map { " \($0.suffix(8))" } ?? "")\(repository.map { " \($0)" } ?? "")\(state)"
    }
}

/// チャットはアプリの中で動くので、アプリが起動していなければ始められない。
func runningChats(_ context: Context) throws -> ChatStore {
    let chats = try ChatStore(paths: context.store.paths)
    guard try chats.isAppRunning() else { throw ToddError(.failed, "TODD.appが起動していません") }
    return chats
}

var currentTab: String? { ProcessInfo.processInfo.environment["TODD_TAB_ID"] }

struct GrillCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "grill", abstract: "Grillの開始と終了宣言", subcommands: [Start.self, Read.self, Finish.self]
    )

    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "タスクのGrillを始める。途中のGrillがあれば、それを前面に出す")
        @Argument(help: "タスク") var task: String
        @Option(help: "追加の依頼を書いたファイル。- なら標準入力") var promptFile: String?
        @Option(help: "使うAI(claude、codex)。省略すると設定に従う") var agent: ChatAgent?
        @Option(help: "モデル(sonnet、opus、Codexのモデル名など)。省略すると、AI自身の設定に従う") var model: String?
        @Option(help: "考える量。Claude Codeは\(AgentCommand.efforts.joined(separator: "、"))、Codexはモデルが対応する値(ultraなど)。省略すると、AI自身の設定に従う") var effort: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let id = try context.openTask(task)
            let chats = try runningChats(context), request = try promptFile.map(readInput)
            let tab = TabOutput(try chats.startGrill(
                id, agent: agent ?? context.store.configuration().agent, model: model, effort: effort, request: request
            ))
            try output.write(tab, text: tab.line)
        }
    }

    struct Read: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "参考のリポジトリを読めるようにする。GrillをしているAIが使う。TODDの外では、場所を返すだけになる")
        @Argument(help: "タスク") var task: String
        @Option(help: "ghqで管理しているリポジトリ。繰り返して指定できる") var repository: [String]
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable {
            let repository: String, path: String
            /// 読めるようになるのが、再開のあとか
            let restart: Bool
        }

        func run() throws {
            guard !repository.isEmpty else { throw ValidationError("--repository を指定してください") }
            let context = try Context()
            let chats = try ChatStore(paths: context.store.paths), id = try context.id(task)
            let repositories = context.repositories, known = try repositories.all()
            let found = try repository.map { reference in
                let name = try repositories.resolve(reference)
                guard let path = known[name] else {
                    throw ToddError(.notFound, "このMacのghqにありません。先に todd repository get で取得してください: \(name)")
                }
                return (name: name, path: path)
            }
            // TODDの外で開いたAIは、自分の許可の設定に従って、そのまま読む。
            let needed = try currentTab.map { try chats.addReferences(found, tab: $0, task: id) } ?? []
            let items = found.map { Item(repository: $0.name, path: $0.path, restart: needed.contains($0.name)) }
            var text = items.map { "\($0.repository)\n\($0.path)" }.joined(separator: "\n")
            if !needed.isEmpty { text += "\n質問せずに応答を終えてください。TODDが、読めるようにして会話を再開します。" }
            try output.write(items, text: text)
        }
    }

    struct Finish: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Grillの終わりを宣言する。GrillをしているAIが使う。TODDの外では、Logsに書くだけになる")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context()
            let chats = try ChatStore(paths: context.store.paths), id = try context.id(task)
            // 場所を特定しただけなら、Grillはこのあと始まる。
            let isLocating = try currentTab.flatMap(chats.tab)?.isLocating == true
            if let currentTab { try chats.finish(.grill, tab: currentTab, task: id) }
            if !isLocating { try context.store.addLog(id, from: "TODD", "Grillを終えた") }
        }
    }
}

struct DraftCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "draft", abstract: "AIによる下書きの開始と終了宣言", subcommands: [Start.self, Finish.self]
    )

    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "タスクの題名、種類、リポジトリ、LinksをAIに整えさせる。本文は書かせない")
        @Argument(help: "タスク") var task: String
        @Option(help: "依頼を書いたファイル。- なら標準入力。省略すると、前回の依頼を使う") var promptFile: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let id = try context.openTask(task)
            let chats = try runningChats(context)
            let request = try promptFile.map(readInput)
            let tab = TabOutput(try chats.startDraft(id, agent: context.store.configuration().agent, request: request))
            try output.write(tab, text: tab.line)
        }
    }

    struct Finish: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "作成の終わりを宣言する。下書きか、内容を書いたAIが使う。TODDの外では、Logsに書くだけになる")
        @Argument(help: "タスク") var task: String

        func run() throws {
            let context = try Context()
            let id = try context.id(task)
            if let currentTab { try ChatStore(paths: context.store.paths).finish(.draft, tab: currentTab, task: id) }
            // TODDのタブで動くのは下書きのAIだけで、本文は書かない。
            try context.store.addLog(id, from: "TODD", currentTab == nil ? "AIが内容を書いた" : "AIが下書きした")
        }
    }
}

struct ChatCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "chat", abstract: "チャットのタブの操作",
        subcommands: [List.self, New.self, Focus.self, Close.self]
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "タブの一覧")
        @OptionGroup var output: OutputOptions

        func run() throws {
            let tabs = try ChatStore(paths: Context().store.paths).tabs().map(TabOutput.init)
            try output.write(tabs, text: tabs.map(\.line).joined(separator: "\n"))
        }
    }

    struct New: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "新しいタブを開く")
        @Option(help: "使うAI(claude、codex)。省略すると設定に従う") var agent: ChatAgent?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let tab = TabOutput(try runningChats(context).open(agent: agent ?? context.store.configuration().agent))
            try output.write(tab, text: tab.line)
        }
    }

    struct Focus: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "タブを前面に出す")
        @Argument(help: "タブのIDか、末尾4文字以上") var tab: String

        func run() throws {
            let chats = try runningChats(Context())
            try chats.requestFocus(chats.resolve(tab).id)
        }
    }

    struct Close: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "タブを閉じる")
        @Argument(help: "タブのIDか、末尾4文字以上") var tab: String

        func run() throws {
            let chats = try runningChats(Context())
            try chats.requestClose(chats.resolve(tab).id)
        }
    }
}

struct HookCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hook", abstract: "AIのhookから呼ばれる内部用のコマンド", shouldDisplay: false
    )
    @Option(help: "設定画面で登録したhookから呼ぶときの、AIの種類。省くと、チャットのAIに引数で渡したhookとして扱う") var agent: ChatAgent?

    /// 標準出力はAIへの指示として読まれるので、進み具合の記入を頼むときのほかは、何も出力しない。
    /// 失敗してもAIの作業は止めず、理由だけを標準エラー出力に残す。
    func run() throws {
        guard agent != nil || currentTab != nil else { return }
        do {
            let input = try FileHandle.standardInput.readToEnd() ?? Data()
            if let agent {
                let response = try WorkHooks.respond(
                    to: input, agent: agent, tab: currentTab, environment: ProcessInfo.processInfo.environment, process: .current(), paths: { try .resolve() }
                )
                if let response { FileHandle.standardOutput.write(response) }
                return
            }
            guard let currentTab else { return }
            let event = try JSONDecoder().decode(ChatEvent.self, from: input)
            try ChatStore(paths: ToddPaths.resolve()).handle(event, tab: currentTab)
        } catch {
            Output.standardError("todd hook: \(error)")
        }
    }
}

extension ChatAgent: ExpressibleByArgument {}

extension Context {
    /// 未完了のタスクのID
    func openTask(_ reference: String) throws -> String {
        let item = try resolve(reference, try store.snapshot())
        guard !item.isDone else { throw ToddError(.failed, "完了したタスクです: \(item.title)") }
        return item.id
    }
}
