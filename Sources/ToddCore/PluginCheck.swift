import Foundation

/// 取り込む前のプラグインを、本番と同じ方法で1回動かした結果。タイムラインにも `cursor` にも保存しない。
public struct PluginCheck: Encodable, Sendable {
    public struct Item: Encodable, Sendable {
        public let externalId: String, occurredAt: Date, title: String, summary: String
        public let author: String?, url: String?
    }

    private static let sampleLimit = 3

    public let folder: String
    public private(set) var id: String?
    public private(set) var name: String?
    public private(set) var version: String?
    public private(set) var kind: PluginManifest.Kind?
    /// 返された項目の数
    public private(set) var items: Int?
    /// 返された出来事の数
    public private(set) var events: Int?
    public private(set) var hasMore: Bool?
    /// 端末のプラグインが返した端末の数
    public private(set) var terminals: Int?
    /// 保存するときと同じ形に整えた、項目の例
    public private(set) var samples: [Item] = []
    /// 外部のサービスを書き換えうるので、呼ばずに残した `method`
    public private(set) var unchecked: [String]?
    /// 動きはするが、作った人の意図と違いそうなこと
    public private(set) var warnings: [String] = []
    public private(set) var error: String?

    /// プラグインのフォルダを探す。直下に `plugin.yaml` があればそれだけを、なければ1階層下にあるものをすべて返す。
    public static func sources(in folder: URL) throws -> [URL] {
        func isPlugin(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.appending(path: "plugin.yaml").path) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ToddError(.notFound, "フォルダが見つかりません: \(Plugin.visible(folder.path))")
        }
        if isPlugin(folder) { return [folder] }
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.hasDirectoryPath && isPlugin($0) }.sorted { $0.path < $1.path }
        guard !children.isEmpty else {
            throw ToddError(.notFound, "このフォルダにも、1階層下のフォルダにも、plugin.yamlがありません: \(Plugin.visible(folder.path))")
        }
        return children
    }

    public init(_ source: URL, environment: [String: String], timeout: TimeInterval = 60, now: Date = Date()) {
        folder = TimelineStore.singleLine(source.path, limit: 1000)
        do {
            let plugin = try Plugin(folder: source, isSource: true)
            (id, name, version, kind) = (plugin.id, plugin.name, plugin.displayVersion, plugin.manifest.type)
            for setting in plugin.manifest.settings ?? [] {
                guard let value = setting.default else { continue }
                do { _ = try setting.parse(value.text) } catch { warnings.append("defaultが型に合いません: \(Self.message(error))") }
            }
            let settings = try plugin.settings(nil)
            switch plugin.manifest.type {
            case .timeline:
                if plugin.fetches {
                    inspect(try PluginRunner.fetch(plugin, settings: settings, cursor: nil, environment: environment, timeout: timeout), now)
                }
                // 外部のサービスを書き換えないように、読むだけの `choices` と `view` だけを呼ぶ。
                try inspectExtensions(plugin, settings: settings, environment: environment, timeout: timeout, now: now)
            case .terminal:
                terminals = try TerminalPlugin(plugin: plugin, settings: settings, environment: environment).terminals().count
            }
        } catch {
            self.error = Self.message(error)
        }
    }

    private mutating func inspect(_ result: FetchResult, _ now: Date) {
        (items, events, hasMore) = (result.items.count, result.events.count, result.hasMore)
        let cutoff = now.addingTimeInterval(-TimelineStore.retention)
        func warn(_ count: Int, _ text: String) { if count > 0 { warnings.append("\(count)件は、\(text)") } }

        let saved = result.items.filter { !$0.externalId.isEmpty && $0.occurredAt >= cutoff }
        let cleaned = saved.map { item in
            let text = TimelineStore.clean(title: item.title, summary: item.summary ?? "", author: item.author, url: item.url)
            return Item(externalId: TimelineStore.singleLine(item.externalId, limit: 300), occurredAt: item.occurredAt,
                title: text.title, summary: text.summary, author: text.author, url: text.url)
        }
        samples = Array(cleaned.prefix(Self.sampleLimit))
        if result.items.isEmpty { warnings.append("項目が0件です。取得できるものがあるはずなら、読み取り方を確かめてください") }
        warn(result.items.count { $0.externalId.isEmpty }, "externalIdが空なので保存されません")
        warn(result.items.count { !$0.externalId.isEmpty && $0.occurredAt < cutoff }, "occurredAtが30日より前なので保存されません")
        warn(saved.count - Set(saved.map(\.externalId)).count, "externalIdがほかの項目と同じなので、1つにまとめられます")
        warn(zip(saved, cleaned).count { $0.url != nil && $1.url == nil }, "urlが http、https、mailto のURLではないので、urlなしで保存されます")
        warn(result.events.count { $0.cleaned == nil }, "eventsの形式に合わないので捨てられます")
        if result.hasMore, result.cursor == nil {
            warnings.append("hasMoreがtrueなのにcursorがないので、同じ取得が繰り返されます")
        }
    }

    private mutating func inspectExtensions(
        _ plugin: Plugin, settings: [String: PluginValue], environment: [String: String], timeout: TimeInterval, now: Date
    ) throws {
        let sample = PluginTask.sample(now: now)
        for action in plugin.manifest.actions ?? [] where action.hasDynamicInputs {
            let choices = try PluginRunner.choices(plugin, action: action, context: .init(task: action.target == .daily ? nil : sample), settings: settings, environment: environment, timeout: timeout)
            for input in action.inputs ?? [] where input.dynamic == true && choices[input.key]?.isEmpty != false {
                warnings.append("\(action.id)の \(input.key) の選択肢がありません")
            }
        }
        if plugin.manifest.view != nil {
            _ = try PluginRunner.view(plugin, tasks: [sample], settings: settings, environment: environment, timeout: timeout)
        }
        let untested = [
            plugin.manifest.actions?.contains { !$0.opensURL } == true ? "action" : nil, plugin.manifest.completion != nil ? "complete" : nil,
            plugin.manifest.events?.isEmpty == false ? "event" : nil,
        ].compactMap(\.self)
        if !untested.isEmpty {
            unchecked = untested
        }
    }

    /// プラグインの出力が混ざるので、端末の表示を乱す文字を取り除く。
    private static func message(_ error: any Error) -> String {
        TimelineStore.plain((error as? ToddError)?.message ?? "\(error)", limit: 2000)
    }
}
