import ArgumentParser
import Foundation
import ToddCore

extension TimelineEntry {
    var line: String {
        let marks = (isFavorite ? "★" : "") + (task == nil ? "" : "✓")
        let date = occurredAt.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        if plugin == "todd" {
            let time = occurredAt.formatted(date: .omitted, time: .shortened)
            return "\(id.suffix(8))  \(date) \(time) \(marks)\(title) - \(author ?? "TODD") - \(summary)"
        }
        return "\(id.suffix(8))  \(date) \(marks)\(title)\(author.map { " - \($0)" } ?? "")"
    }
}

private struct Timeline {
    let context: Context
    let store: TimelineStore
    let catalog: PluginCatalog

    init() throws {
        context = try Context()
        store = try TimelineStore(paths: context.store.paths)
        catalog = PluginCatalog(paths: context.store.paths)
    }

    func plugin(_ id: String) throws -> Plugin {
        if let plugin = catalog[id] { return plugin }
        let known = catalog.plugins.map(\.id).joined(separator: "、")
        throw ToddError(.notFound, "プラグインが見つかりません: \(id)(使えるもの: \(known.isEmpty ? "なし" : known))")
    }

    /// タイムラインに流すプラグイン
    func source(_ id: String) throws -> Plugin {
        let plugin = try plugin(id)
        guard plugin.manifest.type == .timeline else {
            throw ToddError(.invalidInput, "\(plugin.name)は、AIの端末を動かすプラグインです。切り替えるには todd plugin use \(id) を使ってください")
        }
        return plugin
    }
}

/// プラグインを取り込んだり、有効にしたり、端末のプラグインを切り替えたりする人。どれも、オーナーの確認が要る。
private enum Caller {
    /// オーナーがターミナルで直接操作している。
    case owner
    /// チャットのClaude Code。ツールの許可で、オーナーが確認を済ませている。
    case agent

    init(_ paths: ToddPaths) throws {
        if let tab = ProcessInfo.processInfo.environment["TODD_TAB_ID"] {
            // Codexにはコマンド単位の許可がなく、確認なしで実行される。
            guard try ChatStore(paths: paths).tab(tab)?.agent == .claude else {
                throw ToddError(.invalidInput, "このAIからの操作では、オーナーの確認を挟めません。TODDの設定画面か、ターミナルで操作するように、オーナーに頼んでください")
            }
            self = .agent
        } else {
            guard isatty(STDIN_FILENO) == 1 else {
                throw ToddError(.invalidInput, "TODDの設定画面か、ターミナルで直接実行したtoddコマンドで操作してください")
            }
            self = .owner
        }
    }

    func confirm(orFail message: String) throws {
        guard self == .owner else { return }
        Output.standardError("続けるには y を入力してください:")
        guard readLine()?.lowercased() == "y" else { throw ToddError(.failed, message) }
    }
}

struct TimelineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "timeline", abstract: "タイムラインの操作",
        subcommands: [List.self, Show.self, Favorite.self, Unfavorite.self, AddTask.self, Fetch.self]
    )

    /// 取得済みの出来事を、関係するタスクのLogsに書く。
    static func recordEvents(_ context: Context) throws {
        let catalog = PluginCatalog(paths: context.store.paths)
        try TimelineStore(paths: context.store.paths).recordEvents(in: context.store) { catalog[$0]?.name }
    }

    static func write(_ entry: TimelineEntry, _ output: OutputOptions) throws {
        let details = [entry.line, "ID: \(entry.id)", entry.url, entry.summary.isEmpty ? nil : "\n\(entry.summary)"]
        try output.write(entry, text: details.compactMap(\.self).joined(separator: "\n"))
    }

    private static func setFavorite(_ item: String, _ isFavorite: Bool, _ output: OutputOptions) throws {
        let store = try Timeline().store
        try store.setFavorite(try store.resolve(item).id, isFavorite)
        try write(try store.resolve(item), output)
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "新しい順の一覧")
        @Option(help: "プラグインのID") var plugin: String?
        @Flag(help: "お気に入りだけを表示する") var favorite = false
        @Option(help: "件数の上限") var limit = 100
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if limit < 1 { throw ValidationError("件数は1以上で指定してください") }
        }

        func run() throws {
            let timeline = try Timeline(), tasks = timeline.context.store
            let snapshot = try tasks.snapshot()
            try timeline.store.importLogs(from: tasks, snapshot: snapshot, excluding: Set(timeline.catalog.timeline.map(\.name)))
            let entries = try timeline.store.entries(plugin: plugin, favoritesOnly: favorite, limit: limit, snapshot: snapshot)
            try output.write(entries, text: entries.map(\.line).joined(separator: "\n"))
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "項目の内容")
        @Argument(help: "項目のIDか、末尾4文字以上") var item: String
        @OptionGroup var output: OutputOptions

        func run() throws { try TimelineCommand.write(try Timeline().store.resolve(item), output) }
    }

    struct Favorite: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "お気に入りにする。30日を過ぎても消えない")
        @Argument(help: "項目のIDか、末尾4文字以上") var item: String
        @OptionGroup var output: OutputOptions

        func run() throws { try TimelineCommand.setFavorite(item, true, output) }
    }

    struct Unfavorite: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "お気に入りを外す")
        @Argument(help: "項目のIDか、末尾4文字以上") var item: String
        @OptionGroup var output: OutputOptions

        func run() throws { try TimelineCommand.setFavorite(item, false, output) }
    }

    struct AddTask: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "task", abstract: "項目から、件名とリンクの入ったタスクをDraftに作る"
        )
        @Argument(help: "項目のIDか、末尾4文字以上") var item: String
        @Option(help: "タイトル。省略すると項目の件名") var title: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let timeline = try Timeline()
            let entry = try timeline.store.resolve(item)
            let task = try timeline.store.addTask(from: entry, title: title, to: timeline.context.store)
            try timeline.context.write(task, output)
        }
    }

    struct Fetch: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "有効なプラグインで、すぐに取得する")
        @Option(help: "プラグインのID。省略すると有効なものすべて") var plugin: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            let timeline = try Timeline()
            let configuration = try timeline.context.store.configuration().plugins
            func isEnabled(_ plugin: Plugin) -> Bool { configuration[plugin.id]?.enabled == true }
            let plugins = try plugin.map { [try timeline.source($0)] } ?? timeline.catalog.timeline.filter(isEnabled)
            if let plugin = plugins.first(where: { !isEnabled($0) }) {
                throw ToddError(.failed, "\(plugin.name)は無効です。todd plugin enable \(plugin.id) で有効にしてください")
            }
            if plugins.isEmpty { throw ToddError(.failed, "有効なプラグインがありません。todd plugin list で確かめてください") }
            var failures: [String] = []
            for plugin in plugins {
                do {
                    try timeline.store.fetch(
                        plugin, configuration[plugin.id], environment: ProcessInfo.processInfo.environment, force: true
                    )
                } catch {
                    failures.append("\(plugin.name): \((error as? ToddError)?.message ?? "\(error)")")
                }
            }
            try TimelineCommand.recordEvents(timeline.context)
            if !failures.isEmpty { throw ToddError(.failed, failures.joined(separator: "\n")) }
            struct Result: Encodable { let items: Int }
            let count = try timeline.store.entries(snapshot: timeline.context.store.snapshot()).count
            try output.write(Result(items: count), text: "取得しました。タイムラインは\(count)件です")
        }
    }
}

struct PluginCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plugin", abstract: "プラグインの操作",
        subcommands: [List.self, Check.self, Install.self, Remove.self, Enable.self, Disable.self, Use.self, Set.self]
    )

    private struct Description: Encodable {
        let id: String, name: String, version: String, kind: PluginManifest.Kind, enabled: Bool
        /// `config.yaml` で選ばれているが、このMacではまだ切り替えていないか
        let isSwitchPending: Bool
        let settings: [String: String]
        let fetchedAt: Date?
        let error: String?
    }

    private static func write(_ timeline: Timeline, _ plugins: [Plugin], _ output: OutputOptions) throws {
        let configuration = try timeline.context.store.configuration().plugins
        let selection = TerminalSelection(tasks: timeline.context.store)
        let configured = try selection.configured(), current = try selection.current()
        let descriptions = plugins.map { $0.describe(configuration[$0.id]) }
        let values = try plugins.map { plugin in
            let isTerminal = plugin.manifest.type == .terminal
            let status = try timeline.store.status(plugin.id)
            var error = status.error
            var settings: [String: String] = [:]
            do {
                settings = try plugin.settings(configuration[plugin.id]).mapValues(\.text)
            } catch let problem as ToddError {
                error = problem.message
            }
            return Description(
                id: plugin.id, name: plugin.name, version: plugin.manifest.version, kind: plugin.manifest.type,
                enabled: isTerminal ? plugin.id == current.plugin : configuration[plugin.id]?.enabled == true,
                isSwitchPending: isTerminal && plugin.id == configured.plugin && configured != current, settings: settings, fetchedAt: status.fetchedAt, error: error
            )
        }
        let lines = zip(values, descriptions).flatMap { value, settings in
            ["\(value.id)  \(value.name) [\(label(value))]"]
                + settings.split(separator: "\n").map { "  \($0)" }
                + (value.error.map { ["  エラー: \(Plugin.visible($0))"] } ?? [])
        }
        try output.write(values, text: lines.joined(separator: "\n"))
        for problem in timeline.catalog.problems {
            Output.standardError("警告: 読み込めないプラグインです: \(problem.file): \(problem.message)")
        }
    }

    private static func label(_ value: Description) -> String {
        if value.isSwitchPending { return "端末の切り替え待ち" }
        return value.kind == .terminal ? value.enabled ? "端末に使用中" : "端末用" : value.enabled ? "有効" : "無効"
    }

    private static func update(_ id: String, _ output: OutputOptions, _ change: (Timeline, Plugin) throws -> Void) throws {
        let timeline = try Timeline()
        let plugin = try timeline.plugin(id)
        try change(timeline, plugin)
        try write(timeline, [plugin], output)
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "一覧と設定")
        @OptionGroup var output: OutputOptions

        func run() throws {
            let timeline = try Timeline()
            try PluginCommand.write(timeline, timeline.catalog.plugins, output)
        }
    }

    struct Check: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "作ったプラグインを、取り込まずに1回動かして確かめる",
            discussion: "フォルダの直下にplugin.yamlがなければ、1階層下のフォルダにあるプラグインをすべて確かめます。取得したものは保存しません。"
        )
        @Argument(help: "プラグインのフォルダか、プラグインのフォルダを並べたフォルダ") var folder: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            try Self.authorize()
            let environment = ProcessInfo.processInfo.environment
            let checks = try PluginCheck.sources(in: URL(filePath: (folder as NSString).expandingTildeInPath)).map { PluginCheck($0, environment: environment) }
            try output.write(checks, text: checks.map(Self.text).joined(separator: "\n\n"))
            let failures = checks.count { $0.error != nil }
            if failures > 0 { throw ToddError(.failed, "\(checks.count)個のうち\(failures)個のプラグインに問題があります") }
        }

        /// 任意のプログラムを動かすので、確認なしで `todd` を実行できるチャットのCodexからは断る。
        /// チャットのClaude Codeにはツールの許可で確認し、作業のAIは、自分の許可の設定に従う。
        private static func authorize() throws {
            guard let id = currentTab else { return }
            let tab = try ChatStore(paths: ToddPaths.resolve()).tab(id)
            guard let tab, tab.kind == .work || tab.agent == .claude else {
                throw ToddError(.invalidInput, "このAIからの操作では、オーナーの確認を挟めません。ターミナルで todd plugin check を実行するように、オーナーに頼んでください")
            }
        }

        private static func text(_ check: PluginCheck) -> String {
            var lines = [check.id.map { "\($0)  \(check.name ?? "") \(check.version ?? "") [\(check.kind == .terminal ? "端末用" : "タイムライン用")]" } ?? check.folder]
            if let items = check.items { lines.append("  項目: \(items)件\(check.hasMore == true ? "(続きあり)" : "")、出来事: \(check.events ?? 0)件") }
            if let terminals = check.terminals { lines.append("  端末: \(terminals)個(listだけを確かめた)") }
            for item in check.samples {
                lines.append("  - \(item.occurredAt.formatted(Date.ISO8601FormatStyle(timeZone: .current))) \(item.title)\(item.author.map { " - \($0)" } ?? "")")
                lines += [item.url, item.summary.isEmpty ? nil : item.summary].compactMap(\.self).flatMap { $0.split(separator: "\n").map { "    \($0)" } }
            }
            lines += check.warnings.map { "  注意: \($0)" }
            lines.append(check.error.map { "  エラー: \($0.replacing("\n", with: "\n    "))" } ?? "  問題なし")
            return lines.joined(separator: "\n")
        }
    }

    struct Install: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "フォルダにあるプラグインを、このMacに取り込む。取り込み済みなら置き換える",
            discussion: "フォルダの直下にplugin.yamlがなければ、1階層下のフォルダにあるプラグインをすべて取り込みます。タイムラインのプラグインは、有効にするまで動きません。"
        )
        @Argument(help: "プラグインのフォルダか、プラグインのフォルダを並べたフォルダ") var folder: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let store = try Context().store, caller = try Caller(store.paths), installer = PluginInstaller(tasks: store)
            let candidates = try installer.candidates(in: URL(filePath: (folder as NSString).expandingTildeInPath))
            let targets = candidates.filter(\.canInstall)
            Output.standardError("次のプラグインを、このMacに取り込みます。\n" + candidates.map(Self.text).joined(separator: "\n"))
            guard !targets.isEmpty else { throw ToddError(.failed, "取り込めるプラグインがありません") }
            try caller.confirm(orFail: "取り込みませんでした")
            var failures: [String] = []
            for target in targets {
                do { try installer.install(target) } catch { failures.append("\(target.name): \((error as? ToddError)?.message ?? "\(error)")") }
            }
            if !failures.isEmpty { throw ToddError(.failed, failures.joined(separator: "\n")) }
            let timeline = try Timeline(), ids = Swift.Set(targets.compactMap(\.plugin?.id))
            try PluginCommand.write(timeline, timeline.catalog.plugins.filter { ids.contains($0.id) }, output)
        }

        private static func text(_ candidate: PluginInstaller.Candidate) -> String {
            if let error = candidate.error { return "  \(candidate.name): 取り込めません: \(error.replacing("\n", with: "\n    "))" }
            let kind = candidate.plugin?.manifest.type == .terminal ? "端末用" : "タイムライン用"
            let requires = candidate.requires.isEmpty ? "" : "、必要なコマンド: \(candidate.requires.joined(separator: "、"))"
            return "  \(candidate.name) \(candidate.version) [\(kind)\(requires)]" + (candidate.notice.map { "\n    " + $0.replacing("\n", with: "\n    ") } ?? "")
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "追加したプラグインを、このMacから削除する。取得済みの項目と設定は残る")
        @Argument(help: "プラグインのID") var plugin: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            let store = try Context().store, caller = try Caller(store.paths)
            Output.standardError("\(Plugin.visible(plugin))を、このMacから削除します。取得済みの項目と設定は残ります。")
            try caller.confirm(orFail: "削除しませんでした")
            try PluginInstaller(tasks: store).remove(plugin)
            struct Result: Encodable { let removed: String }
            try output.write(Result(removed: plugin), text: "削除しました: \(plugin)")
        }
    }

    struct Enable: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "有効にする。取得した内容はTODDに保存される")
        @Argument(help: "プラグインのID") var plugin: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            try PluginCommand.update(plugin, output) { timeline, plugin in
                _ = try timeline.source(plugin.id)
                let store = timeline.context.store, caller = try Caller(store.paths)
                Output.standardError("\(plugin.name)を、次の設定で有効にします。\n\(plugin.describe(try store.configuration().plugins[plugin.id]))")
                try caller.confirm(orFail: "有効にしませんでした")
                try store.enablePlugin(plugin.id, true)
            }
        }
    }

    struct Disable: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "無効にする。取得済みの項目は残る")
        @Argument(help: "プラグインのID") var plugin: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            try PluginCommand.update(plugin, output) { try $0.context.store.enablePlugin($0.source($1.id).id, false) }
        }
    }

    struct Use: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "AIの端末を動かすプラグインを切り替える。動いているAIは止まり、会話は再開できる")
        @Argument(help: "プラグインのID") var plugin: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            try PluginCommand.update(plugin, output) { timeline, plugin in
                guard plugin.manifest.type == .terminal else {
                    throw ToddError(.invalidInput, "\(plugin.name)は、端末のプラグインではありません。todd plugin enable \(plugin.id) を使ってください")
                }
                let context = timeline.context, caller = try Caller(context.store.paths), configuration = try context.store.configuration().plugins[plugin.id]
                _ = try plugin.settings(configuration)
                let selection = TerminalSelection(tasks: context.store), current = try selection.current()
                if caller == .agent {
                    // ここで切り替えると、このコマンドを実行しているAIも途中で止まる。
                    try context.store.updateConfiguration { $0.terminal = plugin.id }
                    if try selection.configured() != current {
                        Output.standardError("\(plugin.name)を選びました。TODDが、動いているAIを止めてよいかをオーナーに確認してから切り替えます")
                    }
                    return
                }
                guard try current.plugin != plugin.id || selection.configured() != current else { return }
                let runtime = context.runtime(try ChatStore(paths: context.store.paths))
                let running = try? runtime.runningNames()
                let effect = running.map { $0.isEmpty ? "動いているAIはありません。" : "次のAIを止めます。\n" + $0.map { "  \($0)" }.joined(separator: "\n") }
                    ?? "いまのプラグインに問い合わせられないため、動いているAIが残る可能性があります。"
                let lines = [
                    "\(plugin.name)に切り替えます。AIの起動コマンドと環境変数を、このプラグインに渡します。",
                    plugin.describe(configuration), effect,
                ]
                Output.standardError(lines.filter { !$0.isEmpty }.joined(separator: "\n"))
                try caller.confirm(orFail: "切り替えませんでした")
                try runtime.switchTerminal(to: plugin.id, force: running == nil)
            }
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "設定を変える。値を省略すると既定に戻す")
        @Argument(help: "プラグインのID") var plugin: String
        @Argument(help: "設定の名前") var key: String
        @Argument(help: "値") var value: String?
        @OptionGroup var output: OutputOptions

        func run() throws {
            try PluginCommand.update(plugin, output) { try $0.context.store.setPlugin($1, key, to: value) }
        }
    }
}
