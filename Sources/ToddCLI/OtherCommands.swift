import ArgumentParser
import Foundation
import ToddCore

struct Current: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "TODDで選択中のタスク")

    @OptionGroup var output: OutputOptions

    func run() throws {
        let context = try Context()
        let snapshot = try context.store.snapshot()
        try TaskDetail.write(try context.resolve("current", snapshot), snapshot, context.store, output)
    }
}

struct Select: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "TODDで選択中のタスクを変える")

    @Argument(help: "タスク") var task: String
    @Flag(help: "TODDを前面に出す") var open = false
    @OptionGroup var output: OutputOptions

    func run() throws {
        let context = try Context()
        let item = try context.resolve(task, try context.store.snapshot())
        if open {
            try AppBundle.open(context) { try context.store.selectTask(item.id) }
        } else {
            try context.store.selectTask(item.id)
        }
        try context.write(item, output)
    }
}

struct GroupOutput: Encodable {
    let id: String
    let name: String
    let builtIn: Bool

    init(_ group: GroupDefinition) {
        id = group.id.identifier
        name = group.name
        builtIn = if case .builtIn = group.id { true } else { false }
    }
}

struct GroupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "group", abstract: "グループの操作",
        subcommands: [List.self, Add.self, Rename.self, Move.self, Delete.self]
    )

    static func writeAll(_ store: TaskStore, _ output: OutputOptions) throws {
        let groups = try store.configuration().groups
        try output.write(groups.map(GroupOutput.init), text: groups.map(\.name).joined(separator: "\n"))
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "ツリーに表示する順の一覧")
        @OptionGroup var output: OutputOptions

        func run() throws { try GroupCommand.writeAll(try Context().store, output) }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "追加")
        @Argument(help: "名前") var name: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let group = try Context().store.addGroup(name: name)
            try output.write(GroupOutput(group), text: group.name)
        }
    }

    struct Rename: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "名前の変更")
        @Argument(help: "グループの名前かID") var group: String
        @Argument(help: "新しい名前") var name: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            try context.store.renameGroup(try context.group(group, try context.store.snapshot()), to: name)
            try GroupCommand.writeAll(context.store, output)
        }
    }

    struct Move: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "並べ替え。--before がなければ末尾へ移す")
        @Argument(help: "グループの名前かID") var group: String
        @Option(help: "このグループの直前に置く") var before: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            let snapshot = try context.store.snapshot()
            try context.store.moveGroup(
                try context.group(group, snapshot), before: try before.map { try context.group($0, snapshot) }
            )
            try GroupCommand.writeAll(context.store, output)
        }
    }

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "削除。中のタスクはLaterへ移る")
        @Argument(help: "グループの名前かID") var group: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let context = try Context()
            try context.store.deleteGroup(try context.group(group, try context.store.snapshot()))
            try GroupCommand.writeAll(context.store, output)
        }
    }
}

struct TypeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "type", abstract: "タスクの種類の操作", subcommands: [List.self, Add.self, Delete.self]
    )

    static func writeAll(_ store: TaskStore, _ output: OutputOptions) throws {
        let types = try store.configuration().types
        try output.write(types, text: types.map { "\($0.id)  \($0.name)" }.joined(separator: "\n"))
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "一覧")
        @OptionGroup var output: OutputOptions

        func run() throws { try TypeCommand.writeAll(try Context().store, output) }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "追加")
        @Argument(help: "識別子(英小文字、数字、-)") var id: String
        @Option(help: "名前") var name: String
        @Option(help: "SF Symbolsの名前") var icon: String = "circle"
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if !TypeDefinition.isValid(id: id) {
                throw ValidationError("識別子には英小文字、数字、- だけを使ってください")
            }
        }

        func run() throws {
            let store = try Context().store
            try store.addType(TypeDefinition(id: id, name: name, icon: icon))
            try TypeCommand.writeAll(store, output)
        }
    }

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "削除。使っているタスクは「その他」のアイコンになる")
        @Argument(help: "識別子") var id: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let store = try Context().store
            try store.deleteType(id)
            try TypeCommand.writeAll(store, output)
        }
    }
}

struct Daily: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Daily Note", subcommands: [Show.self, Edit.self, Attach.self])

    private struct Note: Encodable { let date: LocalDate, path: String, body: String }

    static func write(_ date: LocalDate, _ store: TaskStore, _ output: OutputOptions) throws {
        let body = try store.dailyNote(date)
        try output.write(Note(date: date, path: store.paths.dailyNote(date).path, body: body), text: body)
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "表示")
        @Argument(help: "日付(YYYY-MM-DD)。省略すると今日") var date: LocalDate?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let store = try Context().store
            try Daily.write(try date ?? store.snapshot().today, store, output)
        }
    }

    struct Edit: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "全体を置き換えるか、追記する")
        @Argument(help: "日付(YYYY-MM-DD)。省略すると今日") var date: LocalDate?
        @Flag(help: "置き換えずに追記する") var append = false
        @Option(help: "内容を読むファイル。- で標準入力") var bodyFile: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let store = try Context().store
            let date = try date ?? store.snapshot().today
            try store.setDailyNote(date, to: try readInput(bodyFile), append: append)
            try Daily.write(date, store, output)
        }
    }

    struct Attach: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "ファイルをコピーして添付し、Markdownのリンクを出力する",
            discussion: "本文は変えません。出力されたリンクを、todd daily edit --append などで書き加えてください。"
        )

        @Argument(help: "添付するファイル") var files: [String]
        @Option(help: "日付(YYYY-MM-DD)。省略すると今日") var date: LocalDate?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let store = try Context().store
            try AttachmentOutput.write(try store.attach(files.map(AttachmentOutput.url), to: .daily(try date ?? store.snapshot().today)), output)
        }
    }
}

struct Refresh: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "ファイルを読み直し、作業のAIの状態を問い合わせて、タスクの状態を調べ直す")

    @OptionGroup var output: OutputOptions

    func run() throws {
        let context = try Context(), chats = try ChatStore(paths: context.store.paths)
        if try chats.tabs().contains(where: { $0.kind == .work }) {
            try context.runtime(chats).refresh()
        }
        let snapshot = try context.store.snapshot()
        struct Result: Encodable { let tasks: Int }
        let count = snapshot.allItems.count
        try output.write(Result(tasks: count), text: "\(count)件のタスクを確認しました")
    }
}

struct Sync: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "タイムラインの記録を、ほかのMacとすぐに合わせる",
        discussion: "アプリの起動中は自動で行う。タスクと設定はファイルなので、保存先のクラウドストレージが同期する。"
    )

    @OptionGroup var output: OutputOptions

    func run() throws {
        let sync = try StateSync(paths: try Context().store.paths)
        try sync.run()
        let replicas = try sync.replicas()
        try output.write(replicas, text: replicas.map { replica in
            let name = "\(replica.name ?? replica.machine)\(replica.isThisMac ? "(このMac)" : "")"
            let exportedAt = replica.exportedAt.map { "\($0.formatted(date: .numeric, time: .shortened))に書き出し" }
            return "\(name): \(replica.error.map { "エラー: \($0)" } ?? exportedAt ?? "")"
        }.joined(separator: "\n"))
    }
}

struct Config: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "設定", subcommands: [Get.self, Set.self])

    enum Key: String, CaseIterable, ExpressibleByArgument {
        /// 日付の切り替え時刻
        case dayStartHour
        case showToddEvents
        /// チャットで使うAI
        case agent
        /// 明るさ、配色、アクセントの色
        case mode, theme, accent
        /// 自分で指定した配色。SlackかTODDの配色の文字列
        case colors
        /// データの保存先。Macごとに持つ。
        case dataRoot

        func value(_ store: TaskStore) throws -> String {
            switch self {
            case .showToddEvents: String(try store.configuration().showToddEvents)
            case .dayStartHour: String(try store.configuration().dayStartHour)
            case .agent: try store.configuration().agent.rawValue
            case .mode: try store.configuration().appearance.mode.rawValue
            case .theme: try store.configuration().appearance.theme.rawValue
            case .accent: try store.configuration().appearance.accent.rawValue
            case .colors: try store.configuration().appearance.colors?.text ?? ""
            case .dataRoot: store.paths.dataRoot.path
            }
        }
    }

    static func write(_ keys: [Key], _ store: TaskStore, _ output: OutputOptions) throws {
        let values = try keys.map { ($0.rawValue, try $0.value(store)) }
        try output.write(
            Dictionary(uniqueKeysWithValues: values),
            text: values.map { "\($0.0): \($0.1)" }.joined(separator: "\n")
        )
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "設定の表示。省略するとすべて")
        @Argument(help: "項目") var key: Key?
        @OptionGroup var output: OutputOptions

        func run() throws {
            try Config.write(key.map { [$0] } ?? Key.allCases, try Context().store, output)
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "設定の変更",
            discussion: "colors には、Slackの配色の文字列か、TODDの6色(背景、ツリーの背景、文字、アクセント、選択中の文字、注意)を渡します。\ndataRoot を変えても、いまのファイルは移動しません。"
        )
        @Argument(help: "項目") var key: Key
        @Argument(help: "値") var value: String
        @OptionGroup var output: OutputOptions

        private func change<Value: RawRepresentable & CaseIterable>(
            _ path: WritableKeyPath<Configuration, Value> & Sendable
        ) throws where Value.RawValue == String {
            guard let value = Value(rawValue: value) else {
                throw ToddError(.invalidInput, "\(Value.allCases.map(\.rawValue).joined(separator: "、")) のどれかを指定してください: \(value)")
            }
            let store = try Context().store
            try store.updateConfiguration { $0[keyPath: path] = value }
            try Config.write([key], store, output)
        }

        func run() throws {
            switch key {
            case .showToddEvents:
                guard let enabled = Bool(value) else { throw ToddError(.invalidInput, "true か false を指定してください") }
                let store = try Context().store
                try store.updateConfiguration { $0.showToddEvents = enabled }
                try Config.write([key], store, output)
            case .dayStartHour:
                guard let hour = Int(value) else { throw ToddError(.invalidInput, "0から23の整数を指定してください: \(value)") }
                let store = try Context().store
                try store.updateConfiguration { $0.dayStartHour = hour }
                try Config.write([key], store, output)
            case .agent: try change(\.agent)
            case .mode: try change(\.appearance.mode)
            case .theme: try change(\.appearance.theme)
            case .accent: try change(\.appearance.accent)
            case .colors:
                let palette = try ThemePalette(parsing: value), store = try Context().store
                try store.updateConfiguration { $0.appearance.use(palette) }
                try Config.write([.theme, .colors], store, output)
            case .dataRoot:
                guard ProcessInfo.processInfo.environment["TODD_TAB_ID"] == nil else {
                    throw ToddError(.invalidInput, "データの保存先は、チャットからは変えられません")
                }
                // いまの保存先が見つからなくても変えられるように、保存先を開かずに書き換える。
                try ToddPaths.setDataRoot(value)
                try Config.write([key], try Context().store, output)
            }
        }
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "保存先、索引、外部コマンドの検査。問題があれば終了コードが1になる")

    @Flag(help: "索引を作り直してから検査する") var rebuildIndex = false
    @OptionGroup var output: OutputOptions

    private static let commands = ["claude", "codex", "git", "ghq"]

    private struct Report: Encodable {
        let dataRoot: String
        let tasks: Int
        let problems: [FileProblem]
        /// 外部コマンドの場所。見つからなければ空文字列。
        let commands: [String: String]
    }

    func run() throws {
        let store = try Context().store
        if rebuildIndex { try store.rebuildIndex() }
        let snapshot = try store.snapshot()
        let problems = try store.problems()
        let required = Set(PluginCatalog(paths: store.paths).plugins.flatMap { $0.manifest.requires ?? [] })
        let commands = (Self.commands + required.subtracting(Self.commands).sorted()).map { ($0, Self.locate($0)) }

        var lines = ["保存先: \(store.paths.dataRoot.path)", "タスク: \(snapshot.allItems.count)件"]
        lines += commands.map { "\($0.0): \($0.1 ?? "見つかりません")" }
        lines += problems.isEmpty ? ["ファイルの問題: なし"] : ["ファイルの問題:"] + problems.map { "  \($0.file): \($0.message)" }
        try output.write(
            Report(
                dataRoot: store.paths.dataRoot.path, tasks: snapshot.allItems.count, problems: problems,
                commands: Dictionary(uniqueKeysWithValues: commands.map { ($0.0, $0.1 ?? "") })
            ),
            text: lines.joined(separator: "\n")
        )
        if !problems.isEmpty { throw ExitCode(1) }
    }

    private static func locate(_ command: String) -> String? {
        (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map { "\($0)/\(command)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

struct Instructions: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "AI向けの指示を表示する。TODDの外で開いたAIが、タスクを読み書きする前に使う",
        discussion: "本文の書き方と、オーナーが instructions.md に書いた指示を出力します。"
    )
    @OptionGroup var output: OutputOptions

    func run() throws {
        let guidance = try AssistantGuide.guidance(ToddPaths.resolve())
        try output.write(guidance, text: guidance.text)
    }
}
