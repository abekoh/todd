import ArgumentParser
import Foundation
import ToddCore

extension TimelineEntry {
    var line: String {
        let marks = (isFavorite ? "★" : "") + (task == nil ? "" : "✓")
        let date = occurredAt.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        return "\(id.suffix(8))  \(date) \(marks)\(title)\(author.map { " - \($0)" } ?? "")"
    }
}

private struct Timeline {
    let context: Context
    let store: TimelineStore
    let catalog: PluginCatalog
    let approvals: PluginApprovals

    init() throws {
        context = try Context()
        store = try TimelineStore(paths: context.store.paths)
        catalog = PluginCatalog(paths: context.store.paths)
        approvals = PluginApprovals(paths: context.store.paths)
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

/// AIの端末を動かすプラグインは、オーナーが直接操作しているときだけ選べる。AIの許可設定はコマンドの書き方しだいで避けられるので、ここでも断る。
private func requireOwner(_ message: String) throws {
    guard ProcessInfo.processInfo.environment["TODD_TAB_ID"] == nil, isatty(STDIN_FILENO) == 1 else {
        throw ToddError(.invalidInput, message)
    }
}

struct TimelineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "timeline", abstract: "タイムラインの操作",
        subcommands: [List.self, Show.self, Favorite.self, Unfavorite.self, AddTask.self, Fetch.self]
    )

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
            let entries = try Timeline().store.entries(plugin: plugin, favoritesOnly: favorite, limit: limit)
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
            let approvals = try timeline.approvals.read()
            let plugins = try plugin.map { [try timeline.source($0)] }
                ?? timeline.catalog.timeline.filter { approvals[$0.id] != nil }
            for plugin in plugins {
                let command = "todd plugin enable \(plugin.id)"
                switch PluginApprovals.state(plugin.id, approvals, configuration) {
                case .enabled: break
                case .disabled: throw ToddError(.failed, "\(plugin.name)は無効です。\(command) で有効にしてください")
                case .changed:
                    throw ToddError(.failed, "\(plugin.name)の設定が、有効にしたあとで変わっています。todd plugin list で確かめ、\(command) で認めてください")
                }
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
            if !failures.isEmpty { throw ToddError(.failed, failures.joined(separator: "\n")) }
            struct Result: Encodable { let items: Int }
            let count = try timeline.store.entries().count
            try output.write(Result(items: count), text: "取得しました。タイムラインは\(count)件です")
        }
    }
}

struct PluginCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plugin", abstract: "プラグインの操作",
        subcommands: [List.self, Enable.self, Disable.self, Use.self, Set.self]
    )

    private struct Description: Encodable {
        let id: String, name: String, version: String, kind: PluginManifest.Kind, enabled: Bool
        /// 有効にしたあとで設定が変わり、確認を待っているか
        let needsApproval: Bool
        let settings: [String: String]
        let fetchedAt: Date?
        let error: String?
    }

    private static func write(_ timeline: Timeline, _ plugins: [Plugin], _ output: OutputOptions) throws {
        let configuration = try timeline.context.store.configuration().plugins
        let approvals = try timeline.approvals.read()
        let terminal = try TerminalSelection(paths: timeline.context.store.paths).read()
        let descriptions = plugins.map { $0.describe(configuration[$0.id]) }
        let values = try plugins.map { plugin in
            let state = plugin.manifest.type == .terminal
                ? terminal.state(plugin.id, configuration) : PluginApprovals.state(plugin.id, approvals, configuration)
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
                enabled: state == .enabled, needsApproval: state == .changed, settings: settings, fetchedAt: status.fetchedAt, error: error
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
        if value.needsApproval { return "設定の確認待ち" }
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

    struct Enable: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "有効にする。取得した内容はTODDに保存される")
        @Argument(help: "プラグインのID") var plugin: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            try PluginCommand.update(plugin, output) { timeline, plugin in
                _ = try timeline.source(plugin.id)
                try requireOwner("プラグインは、タイムラインの画面か、ターミナルで直接実行したtoddコマンドで有効にしてください")
                let configuration = try timeline.context.store.configuration().plugins[plugin.id]
                Output.standardError("\(plugin.name)を、次の設定で有効にします。\n\(plugin.describe(configuration))\n続けるには y を入力してください:")
                guard readLine()?.lowercased() == "y" else { throw ToddError(.failed, "有効にしませんでした") }
                try timeline.approvals.approve(plugin.id, configuration)
            }
        }
    }

    struct Disable: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "無効にする。取得済みの項目は残る")
        @Argument(help: "プラグインのID") var plugin: String
        @OptionGroup var output: OutputOptions

        func run() throws {
            try PluginCommand.update(plugin, output) { try $0.approvals.revoke($0.source($1.id).id) }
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
                try requireOwner("端末のプラグインは、チャットの画面か、ターミナルで直接実行したtoddコマンドで切り替えてください")
                let context = timeline.context, configuration = try context.store.configuration().plugins
                guard try TerminalSelection(paths: context.store.paths).read().state(plugin.id, configuration) != .enabled else { return }
                let runtime = context.runtime(try ChatStore(paths: context.store.paths))
                let running = try? runtime.runningNames()
                let effect = running.map { $0.isEmpty ? "動いているAIはありません。" : "次のAIを止めます。\n" + $0.map { "  \($0)" }.joined(separator: "\n") }
                    ?? "いまのプラグインに問い合わせられないため、動いているAIが残る可能性があります。"
                let lines = [
                    "\(plugin.name)に切り替えます。AIの起動コマンドと環境変数を、このプラグインに渡します。",
                    plugin.describe(configuration[plugin.id]), effect, "続けるには y を入力してください:",
                ]
                Output.standardError(lines.filter { !$0.isEmpty }.joined(separator: "\n"))
                guard readLine()?.lowercased() == "y" else { throw ToddError(.failed, "切り替えませんでした") }
                try runtime.switchTerminal(to: plugin, configuration[plugin.id], force: running == nil)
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
            try PluginCommand.update(plugin, output) { timeline, plugin in
                guard let setting = plugin.manifest.settings?.first(where: { $0.key == key }) else {
                    let known = (plugin.manifest.settings ?? []).map(\.key).joined(separator: "、")
                    throw ToddError(.notFound, "設定が見つかりません: \(key)(\(known))")
                }
                let text = try value.map { try setting.parse($0).text }
                let store = timeline.context.store
                let state = PluginApprovals.state(plugin.id, try timeline.approvals.read(), try store.configuration().plugins)
                try store.updateConfiguration { $0.plugins[plugin.id, default: PluginConfiguration()].settings[key] = text }
                // 有効なまま自分で変えた設定は、あらためて確認しない。チャットのAIが変えたときは、オーナーの確認を待つ。
                // 同時にほかから変えられた設定まで認めないように、承認済みの設定に、この変更だけを加える。
                guard plugin.manifest.type == .timeline, state == .enabled, ProcessInfo.processInfo.environment["TODD_TAB_ID"] == nil,
                    var approved = try timeline.approvals.read()[plugin.id] else { return }
                approved[key] = text
                try timeline.approvals.approve(plugin.id, PluginConfiguration(settings: approved))
            }
        }
    }
}
