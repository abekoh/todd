import ArgumentParser
import Foundation
import ToddCore

/// プラグインは任意のプログラムなので、動かせるAIを限る。確認なしで `todd` を実行できるチャットのCodexと、
/// 内容を作成するAIは断る。チャットのClaude Codeにはツールの許可で確認し、作業のAIは、自分の許可の設定に従う。
/// プラグインのボタンから始めたチャットは、AIの種類によらず、そのプラグインを実行できる。`plugin` は実行するもので、複数なら `nil`。
func authorizePluginExecution(_ plugin: String?, orAsk message: String) throws {
    guard let id = currentTab else { return }
    let tab = try ChatStore(paths: ToddPaths.resolve()).tab(id)
    guard let tab, tab.kind == .work || (tab.kind == .plugin && plugin == tab.plugin) || (tab.agent == .claude && tab.kind != .draft) else {
        throw ToddError(.invalidInput, "このAIからの操作では、オーナーの確認を挟めません。\(message)ように、オーナーに頼んでください")
    }
}

/// 裏で通知する別のプロセスを起動する。終わりは待たない。
enum EventDelivery {
    static func startIfNeeded() {
        guard let paths = try? ToddPaths.resolve(), PluginRecords.hasPendingEvents(paths) else { return }
        // Codexのサンドボックスの中ではプラグインが動かないことがあるので、アプリに任せる。
        if let tab = currentTab, (try? ChatStore(paths: paths).tab(tab))?.agent != .claude { return }
        guard let executable = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["plugin", "deliver"]
        process.environment = ProcessInfo.processInfo.environment.filter { $0.key != "TODD_TAB_ID" }
        (process.standardInput, process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
        try? process.run()
    }
}

private struct Extensions {
    let context: Context
    let host: PluginHost
    let enabled: [Plugin]

    init() throws {
        context = try Context()
        host = PluginHost(tasks: context.store, environment: ProcessInfo.processInfo.environment)
        enabled = PluginHost.enabled(host.catalog, try context.store.configuration().plugins)
    }

    func plugin(_ id: String) throws -> Plugin {
        guard let plugin = enabled.first(where: { $0.id == id }) else {
            let known = enabled.map(\.id).joined(separator: "、")
            throw ToddError(.notFound, "有効なプラグインが見つかりません: \(id)(有効なもの: \(known.isEmpty ? "なし" : known))")
        }
        return plugin
    }
}

extension PluginCommand {
    struct Actions: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "有効なプラグインのボタンと、完了のときの操作",
            discussion: "タスクを指定すると、そのタスクに出るものだけを表示します。指定しなければ、宣言されているものすべてです。"
        )
        @Argument(help: "タスク") var task: String?
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable {
            struct Input: Encodable { let key: String, label: String, type: String, choices: [String]?, `default`: String?, dynamic: Bool, required: Bool }
            let plugin: String, action: String?, target: String, label: String
            let inputs: [Input]?
            /// 完了のときの操作で、画面では初めから選んであるか
            let checked: Bool?
            /// 実行するとURLを返すだけのボタンで、開くURL。タスクを指定したときだけ入る。
            let url: String?
        }

        func run() throws {
            let extensions = try Extensions()
            let data = try task.map { try extensions.context.store.data(of: extensions.context.id($0)) }
            let keys = data.map { Swift.Set($0.keys) }
            var items: [Item] = []
            for target in PluginManifest.Action.Target.allCases {
                let actions = data.map { PluginHost.actions(target, data: $0, in: extensions.enabled) }
                    ?? extensions.enabled.flatMap { plugin in (plugin.manifest.actions ?? []).filter { $0.target == target }.map { (plugin, $0) } }
                // タスクを指定したら、Daily Noteのボタンは出さない。
                if task != nil, target == .daily { continue }
                items += actions.map { plugin, action in
                    Item(plugin: plugin.id, action: action.id, target: target.rawValue, label: action.label, inputs: action.inputs?.map {
                        .init(key: $0.key, label: $0.label, type: $0.type.rawValue, choices: $0.choices, default: $0.defaultText, dynamic: $0.dynamic == true, required: $0.required == true)
                    }, checked: nil, url: data.flatMap { action.url(in: $0)?.absoluteString })
                }
            }
            let completions = keys.map { PluginHost.completions(keys: [$0], in: extensions.enabled) }
                ?? extensions.enabled.compactMap { plugin in plugin.manifest.completion.map { (plugin, $0) } }
            items += completions.map { Item(plugin: $0.id, action: nil, target: "completion", label: $1.label, inputs: nil, checked: $1.checked == true, url: nil) }
            let lines = items.map { "\($0.plugin)  \($0.action ?? "--completion")  [\($0.target)] \($0.label)" }
            try output.write(items, text: lines.joined(separator: "\n"))
        }
    }

    struct Run: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "プラグインのボタンか、完了のときの操作を実行する",
            discussion: "--completion は、完了の画面のチェックボックスにあたります。タスクは完了にしないので、続けて task done を使います。"
        )
        @Argument(help: "プラグインのID") var plugin: String
        @Argument(help: "ボタンのID。plugin actions で調べる") var action: String?
        @Flag(help: "完了のときの操作を実行する") var completion = false
        @Option(help: "対象のタスク") var task: String?
        @Option(help: "Noteのボタンで使うNoteの題。省くと先頭のNote") var note: String?
        @Option(help: "Daily Noteのボタンで使う日付。省くと今日") var date: LocalDate?
        @Option(help: "入力。key=value の形で、繰り返し指定する") var input: [String] = []
        @Flag(help: "実行せずに、動的な選択肢を取得する") var choices = false
        @OptionGroup var output: OutputOptions

        func validate() throws {
            if completion == (action != nil) { throw ValidationError("ボタンのIDか --completion の、どちらか一方を指定してください") }
            if completion, task == nil || note != nil || date != nil || !input.isEmpty || choices {
                throw ValidationError("--completion では、--task だけを指定してください")
            }
            if input.contains(where: { !$0.contains("=") }) { throw ValidationError("--input は key=value の形で指定してください") }
        }

        func run() throws {
            try authorizePluginExecution(plugin, orAsk: "TODDの画面か、ターミナルで操作する")
            let extensions = try Extensions(), plugin = try extensions.plugin(plugin)
            let store = extensions.context.store
            if completion {
                let snapshot = try store.snapshot()
                let item = try extensions.context.resolve(task!, snapshot)
                let ids = snapshot.subtasks(of: item.id).filter { !$0.isDone }.map(\.id) + [item.id]
                let keys = try ids.map { try store.dataKeys(of: $0) }
                guard !PluginHost.completions(keys: keys, in: [plugin]).isEmpty else {
                    throw ToddError(.failed, "このタスクには、\(plugin.name)の完了のときの操作がありません")
                }
                let warnings = try extensions.host.complete(ids, plugins: [plugin.id])
                if !warnings.isEmpty { throw ToddError(.failed, warnings.joined(separator: "\n")) }
                struct Result: Encodable { let plugin: String, task: String }
                return try output.write(Result(plugin: plugin.id, task: item.id), text: "実行しました")
            }
            guard let action = plugin.manifest.actions?.first(where: { $0.id == action }) else {
                let known = (plugin.manifest.actions ?? []).map(\.id).joined(separator: "、")
                throw ToddError(.notFound, "ボタンが見つかりません: \(action!)(\(known.isEmpty ? "なし" : known))")
            }
            let context = try context(action, extensions)
            if choices {
                let found = try extensions.host.choices(plugin, action, context)
                let lines = found.sorted { $0.key < $1.key }.flatMap { key, values in values.map { "\(key)  \($0.value)  \($0.label)" } }
                return try output.write(found.mapValues { $0.map { ["value": $0.value, "label": $0.label] } }, text: lines.joined(separator: "\n"))
            }
            let values = Swift.Dictionary(input.map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return (String(parts[0]), String(parts[1]))
            }, uniquingKeysWith: { $1 })
            let outcome = try extensions.host.run(plugin, action, context, inputs: values)
            // チャットは画面のボタンから始める。CLIからは始めず、依頼文を見せる。AIがAIを増やし続けないようにするためでもある。
            let prompt = outcome.prompt.map { "チャットは始めていません。プラグインの依頼文:\n\($0)" }
            let message = outcome.message ?? (action.opensURL ? nil : "実行しました")
            try output.write(outcome, text: [message, outcome.url, prompt].compactMap(\.self).joined(separator: "\n"))
        }

        private func context(_ action: PluginManifest.Action, _ extensions: Extensions) throws -> PluginContext {
            let store = extensions.context.store
            if action.target == .daily {
                guard task == nil, note == nil else { throw ToddError(.invalidInput, "Daily Noteのボタンには、--task と --note を指定できません") }
                let day = try date ?? store.snapshot().today
                return PluginContext(daily: .init(date: day, text: try store.dailyNote(day)))
            }
            guard let task, date == nil else { throw ToddError(.invalidInput, "このボタンには --task を指定してください(--date は使えません)") }
            if action.target == .task, note != nil { throw ToddError(.invalidInput, "タスクのボタンには、--note を指定できません") }
            let id = try extensions.context.id(task)
            guard PluginHost.actions(action.target, data: try store.data(of: id), in: [try extensions.plugin(self.plugin)]).contains(where: { $0.action == action }) else {
                throw ToddError(.failed, "このタスクには出ないボタンです: \(action.label)")
            }
            guard action.target == .note else { return try extensions.host.context(task: id, note: nil) }
            guard let title = try note ?? store.body(of: id).notes.first?.title else { throw ToddError(.notFound, "Noteがありません") }
            return try extensions.host.context(task: id, note: title)
        }
    }

    struct View: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "タスクの詳細とツリーに出す内容を、取り直して表示する")
        @Argument(help: "タスク") var task: String
        @Option(help: "プラグインのID") var plugin: String?
        @OptionGroup var output: OutputOptions

        private struct Item: Encodable { let plugin: String, badge: String?, rows: [PluginDisplay.Row]?, error: String? }

        func run() throws {
            try authorizePluginExecution(plugin, orAsk: "TODDの画面で確かめる")
            let extensions = try Extensions(), id = try extensions.context.id(task)
            let keys = try extensions.context.store.dataKeys(of: id)
            let targets = try (plugin.map { [try extensions.plugin($0)] } ?? extensions.enabled).filter {
                PluginHost.shows($0, keys: keys, on: .open) || PluginHost.shows($0, keys: keys, on: .interval)
            }
            for target in targets { try extensions.host.refreshView(target, tasks: [id]) }
            let views = try PluginRecords(paths: extensions.context.store.paths).views()
            let items = targets.compactMap { target in
                views.first { $0.plugin == target.id && $0.task == id }.map { Item(plugin: target.id, badge: $0.display.badge, rows: $0.display.rows, error: $0.error) }
            }
            let lines = items.flatMap { item in
                ["\(item.plugin)\(item.badge.map { "  [\($0)]" } ?? "")"]
                    + (item.rows ?? []).map { "  \($0.label.map { "\($0): " } ?? "")\($0.text)\($0.url.map { "  \($0)" } ?? "")" }
                    + (item.error.map { ["  エラー: \(Plugin.visible($0))"] } ?? [])
            }
            try output.write(items, text: lines.joined(separator: "\n"))
        }
    }

    /// `todd` がタスクを変えたあと、裏で起動する。
    struct Deliver: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "まだ知らせていない出来事を、プラグインに知らせる", shouldDisplay: false)

        func run() throws {
            guard currentTab == nil else { throw ToddError(.invalidInput, "AIのタブからは使えません") }
            try PluginHost(tasks: try Context().store, environment: ProcessInfo.processInfo.environment).deliverEvents()
        }
    }
}
