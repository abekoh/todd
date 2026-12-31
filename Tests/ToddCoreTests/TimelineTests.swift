import Foundation
import Testing
@testable import ToddCore

@Suite struct TimelineTests {
    let root = URL.temporaryDirectory.appending(path: "todd-timeline-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let paths: ToddPaths

    init() throws {
        paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local"))
    }

    /// シェルスクリプトで書いたプラグインを置く。
    private func plugin(_ script: String, id: String = "sample", manifest: String = "") throws -> Plugin {
        let folder = paths.plugins.appending(path: id, directoryHint: .isDirectory)
        try write("#!/bin/sh\n" + script, to: folder.appending(path: "run"))
        try write("""
            id: \(id)
            name: 見本
            version: 0.1.0
            protocolVersion: 1
            icon: envelope
            executable: ./run
            \(manifest)
            """, to: folder.appending(path: "plugin.yaml"))
        return try Plugin(folder: folder)
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func item(_ id: String, _ title: String = "件名", age: TimeInterval = 0, url: String? = nil) -> FetchedItem {
        FetchedItem(
            externalId: id, occurredAt: Date(timeIntervalSinceNow: -age), title: title, summary: "抜粋", author: "送信者", url: url
        )
    }

    private let environment = ["PATH": "/usr/bin:/bin"]

    @Test func fetchesUntilThereIsNoMoreAndPassesTheCursorBack() throws {
        let plugin = try plugin("""
            request=$(cat); echo "$request" >> '\(root.path)/log'
            now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
            case "$request" in
            *'"page":2'*) echo "{\\"items\\":[{\\"externalId\\":\\"b\\",\\"occurredAt\\":\\"$now\\",\\"title\\":\\"2件目\\"}],\\"cursor\\":{\\"page\\":3}}" ;;
            *) echo "{\\"items\\":[{\\"externalId\\":\\"a\\",\\"occurredAt\\":\\"$now\\",\\"title\\":\\"1件目\\"}],\\"cursor\\":{\\"page\\":2},\\"hasMore\\":true}" ;;
            esac
            """, manifest: """
            settings:
              - {key: query, label: 条件, type: string, default: "in:inbox"}
              - {key: account, label: 番号, type: number, default: 0}
            """)
        let store = try TimelineStore(paths: paths)
        #expect(try store.fetch(plugin, PluginConfiguration(settings: ["account": "2"]), environment: environment))
        #expect(try Set(store.entries().map(\.title)) == ["1件目", "2件目"])
        let log = try String(contentsOf: root.appending(path: "log"), encoding: .utf8)
        #expect(log.contains(#""query":"in:inbox""#) && log.contains(#""account":2"#) && log.contains(#""method":"fetch""#))
        // 間隔が過ぎるまでは、もう一度取得しない。
        #expect(try !store.fetch(plugin, nil, environment: environment))
        #expect(try store.fetch(plugin, nil, environment: environment, force: true))
        #expect(try store.entries().count == 2)
    }

    @Test func recordsFailuresWithoutMovingTheCursor() throws {
        let store = try TimelineStore(paths: paths)
        try store.save(FetchResult(items: [item("a")], cursor: "1", hasMore: false), "sample")

        for (script, reason) in [("echo だめ >&2; exit 3", "だめ"), ("echo こわれた", "読み取れません"), ("exit 4", "終了コード 4")] {
            let plugin = try plugin(script)
            let error = #expect(throws: ToddError.self) { try store.fetch(plugin, nil, environment: environment, force: true) }
            #expect(error?.message.contains(reason) == true)
        }
        let status = try store.status("sample")
        #expect(status.failures == 3 && status.cursor == "1" && status.error?.contains("終了コード") == true)
        // 失敗が続くほど間隔を延ばし、1時間で止める。
        let attempted = try #require(status.attemptedAt)
        #expect(status.nextAttempt(interval: 300) == attempted.addingTimeInterval(2400))
        var worse = status
        worse.failures = 9
        #expect(worse.nextAttempt(interval: 300) == attempted.addingTimeInterval(3600))
        #expect(worse.nextAttempt(interval: 7200) == attempted.addingTimeInterval(7200))

        let missing = try plugin("exit 0", manifest: "requires: [todd-no-such-command]")
        #expect(throws: ToddError.self) { try store.fetch(missing, nil, environment: environment, force: true) }
    }

    @Test func stopsPluginsThatDoNotFinish() throws {
        let store = try TimelineStore(paths: paths)
        let plugin = try plugin("exec sleep 30")
        let start = Date()
        let error = #expect(throws: ToddError.self) {
            try store.fetch(plugin, nil, environment: environment, force: true, timeout: 0.3)
        }
        #expect(error?.message.contains("終わりませんでした") == true)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func updatesItemsButKeepsMarksAndExpiresOldOnes() throws {
        let day = 24.0 * 3600
        let clock = Clock()
        let store = try TimelineStore(paths: paths, now: { clock.now })
        let items = [item("a", "古い件名"), item("b"), item("old", age: 31 * day)]
        try store.save(FetchResult(items: items, cursor: nil, hasMore: false), "sample")
        #expect(try store.entries().count == 2)
        let id = try #require(try store.entries().first { $0.externalId == "a" }?.id)
        try store.setFavorite(id, true)
        try store.setTask(id, "task")

        try store.save(FetchResult(items: [item("a", "新しい件名")], cursor: nil, hasMore: false), "sample")
        let updated = try store.resolve(String(id.suffix(8)))
        #expect(updated.id == id && updated.title == "新しい件名" && updated.isFavorite && updated.task == "task")

        clock.now = Date(timeIntervalSinceNow: 31 * day)
        try store.removeExpired()
        #expect(try store.entries().map(\.id) == [id])
        #expect(try store.entries(favoritesOnly: true).count == 1 && store.entries(plugin: "other").isEmpty)
        // 間違えて外しても戻せるように、期限を過ぎた項目も1日は残す。
        try store.setFavorite(id, false)
        try store.removeExpired()
        #expect(try store.entries().map(\.id) == [id])
        clock.now += 2 * day
        try store.removeExpired()
        #expect(try store.entries().isEmpty)
        #expect(throws: ToddError.self) { try store.resolve("%%%%") }
    }

    private final class Clock: @unchecked Sendable { var now = Date() }

    @Test func cleansTextFromOutside() throws {
        let store = try TimelineStore(paths: paths)
        let title = "a\u{1b}]52;c;x\u{07}b\n\u{202E}c](https://evil.example) \\"
        try store.save(FetchResult(items: [
            item("a", title, url: "https://example.com/a"), item("b", " \u{200B}\n", url: "file:///etc/passwd"),
        ], cursor: nil, hasMore: false), "sample")
        let entries = try store.entries()
        let a = try #require(entries.first { $0.externalId == "a" }), b = try #require(entries.first { $0.externalId == "b" })
        #expect(a.title == "a ]52;c;x b c](https://evil.example) \\")
        #expect(b.title == "(件名なし)" && b.url == nil)

        // 件名に記号があっても、参考リンクは元の項目を指す。
        let tasks = try TaskStore(paths: paths)
        let task = try store.addTask(from: a, to: tasks)
        #expect(try store.resolve(a.id).task == task.id)
        let links = try tasks.body(of: task.id).referenceLinks
        #expect(links.map(\.url.absoluteString) == ["https://example.com/a"] && links.map(\.title) == [a.title])
    }

    @Test func readsManifestsAndReportsBrokenOnes() throws {
        let good = try plugin("", manifest: """
            links:
              - {pattern: "https://mail.example.com/*", label: Mail}
            settings:
              - {key: mode, label: 種類, type: choice, choices: [a, b], default: a}
            """)
        try write("id: other\n", to: paths.plugins.appending(path: "broken/plugin.yaml"))
        // フォルダの外の実行ファイルは使わせない。
        _ = try? plugin("", id: "outside")
        try write("id: outside\nname: x\nversion: '1'\nprotocolVersion: 1\nicon: x\nexecutable: ../sample/run\n", to: paths.plugins.appending(path: "outside/plugin.yaml"))

        let catalog = PluginCatalog(folders: [paths.plugins])
        #expect(catalog.plugins == [good])
        #expect(catalog.problems.count == 2)
        #expect(catalog.label(for: URL(string: "https://mail.example.com/1")!) == "Mail")
        #expect(catalog.label(for: URL(string: "https://example.com/https://mail.example.com/")!) == nil)
        #expect(try good.settings(PluginConfiguration(settings: ["mode": "b"])) == ["mode": .string("b")])
        #expect(throws: ToddError.self) { try good.settings(PluginConfiguration(settings: ["mode": "c"])) }
    }

    @Test func keepsPluginSettingsInTheSharedConfiguration() throws {
        let store = try TaskStore(paths: paths)
        try store.updateConfiguration {
            $0.plugins["gmail"] = PluginConfiguration(settings: ["query": "in:inbox -label:x", "account": "1"])
        }
        let loaded = try TaskStore(paths: paths).configuration()
        #expect(loaded.plugins["gmail"]?.settings == ["query": "in:inbox -label:x", "account": "1"])
    }
}

@Suite struct PluginApprovalTests {
    /// 共有の設定はAIや別の端末からも書き換えられるので、それだけでは取得を始めさせない。
    @Test func sharedSettingsCannotStartOrChangeFetching() throws {
        let root = URL.temporaryDirectory.appending(path: "todd-approval-\(UUIDv7.generate())", directoryHint: .isDirectory)
        let paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local"))
        try FileManager.default.createDirectory(at: paths.dataRoot, withIntermediateDirectories: true)
        try "plugins:\n  - id: gmail\n    enabled: true\n".write(to: paths.config, atomically: true, encoding: .utf8)
        let store = try TaskStore(paths: paths), approvals = PluginApprovals(paths: paths)
        func state() throws -> PluginApprovals.State {
            PluginApprovals.state("gmail", try approvals.read(), try store.configuration().plugins)
        }
        #expect(try state() == .disabled)
        try approvals.approve("gmail", try store.configuration().plugins["gmail"])
        #expect(try state() == .enabled)
        try store.updateConfiguration { $0.plugins["gmail"] = PluginConfiguration(settings: ["query": "in:anywhere"]) }
        #expect(try state() == .changed)
        try approvals.revoke("gmail")
        #expect(try state() == .disabled)

        let file = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
            .first { $0.lastPathComponent == "plugins.json" })
        #expect(!file.path.contains("/local/") && !file.path.contains("/data/"))
    }
}

@Suite struct PluginDescriptionTests {
    @Test func namesCannotControlTheTerminal() throws {
        let folder = URL.temporaryDirectory.appending(path: "todd-name-\(UUIDv7.generate())/sample", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appending(path: "run").path, contents: Data(), attributes: [.posixPermissions: 0o755])
        func load(_ name: String) throws -> Plugin {
            try #"{id: sample, name: "\#(name)", version: 0.1.0, protocolVersion: 1, icon: star, executable: ./run}"#
                .write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
            return try Plugin(folder: folder)
        }
        #expect(try load("Google カレンダー").name == "Google カレンダー")
        for name in ["", #"a\nb"#, #"a\rb"#, #"a\eb"#, #"a\u202Eb"#, String(repeating: "x", count: 41)] {
            #expect(throws: ToddError.self) { try load(name) }
        }
    }

    @Test func settingsCannotPretendToBeOthers() {
        #expect(Plugin.visible("in:inbox 重要") == "in:inbox 重要")
        #expect(Plugin.visible("a\nquery: \"b\"\u{202E}\u{200B}\u{3164}") == #"a\u{A}query: \"b\"\u{202E}\u{200B}\u{3164}"#)
    }
}

/// 同梱のGmailプラグインを、`gws` の代わりのスクリプトで動かす。
@Suite struct GmailPluginTests {
    let root = URL.temporaryDirectory.appending(path: "todd-gmail-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let store: TimelineStore
    let plugin: Plugin
    let environment: [String: String]

    init() throws {
        let manager = FileManager.default
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appending(path: "plugins/gmail", directoryHint: .isDirectory), bin = root.appending(path: "bin")
        try manager.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try manager.copyItem(at: repository.appending(path: "Plugins/gmail"), to: folder)
        let built = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "gmail-plugin")
        try manager.copyItem(at: built, to: folder.appending(path: "gmail-plugin"))
        plugin = try Plugin(folder: folder)
        store = try TimelineStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
    }

    private final class Marker {}

    /// `ids` にあるメールを返す `gws`。呼び出しを1行ずつ記録する。
    private func setMail(_ ids: [String], failure: String = "") throws {
        let list = ids.map { #"{"id":"\#($0)"}"# }.joined(separator: ",")
        let gws = root.appending(path: "bin/gws")
        try """
            #!/bin/sh
            echo "$4 $6" >> '\(root.path)/log'
            \(failure)
            if [ "$4" = list ]; then echo '{"messages":[\(list)]}'; exit; fi
            id=$(printf '%s' "$6" | sed 's/.*"id":"\\([^"]*\\)".*/\\1/')
            if [ "$id" = gone ]; then echo '{"error":{"code":404,"message":"Not found"}}'; exit 1; fi
            echo '{"id":"'$id'","internalDate":"'$(date +%s)'000","snippet":"A &amp; B&#39;s &lt;x&gt;","payload":{"headers":[{"name":"From","value":"\\"山田 太郎\\" <taro@example.com>"},{"name":"Subject","value":"件名 '$id'"}]}}'
            """.write(to: gws, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gws.path)
    }

    private func calls(_ method: String) throws -> [String] {
        try String(contentsOf: root.appending(path: "log"), encoding: .utf8).split(separator: "\n")
            .filter { $0.hasPrefix(method) }.map(String.init)
    }

    @Test func loadsOnlyNewMail() throws {
        try setMail(["gone", "m1"])
        try store.fetch(plugin, nil, environment: environment)
        let entry = try #require(try store.entries().first)
        #expect(try store.entries().count == 1)
        #expect(entry.title == "件名 m1" && entry.author == "山田 太郎" && entry.summary == "A & B's <x>")
        #expect(entry.url == "https://mail.google.com/mail/u/0/#all/m1")
        #expect(try calls("list").first?.contains("(in:inbox) after:") == true)

        try setMail(["m2", "gone", "m1"])
        try store.fetch(plugin, nil, environment: environment, force: true)
        #expect(try store.entries().count == 2)
        #expect(try calls("get").count == 3)

        // 条件を変えたら、最初から取り直す。
        try store.fetch(plugin, PluginConfiguration(settings: ["query": "from:x OR from:y"]), environment: environment, force: true)
        #expect(try calls("list").last?.contains("(from:x OR from:y) after:") == true)
        #expect(try calls("get").count == 6 && store.entries().count == 2)
    }

    @Test func continuesWhenThereIsMoreThanOneBatch() throws {
        try setMail((0..<230).map { "m\($0)" })
        try store.fetch(plugin, nil, environment: environment)
        #expect(try store.entries().count == 230)
        #expect(try calls("list").count == 2 && calls("get").count == 230)
    }

    /// 先に8件を並行して取得するので、9件目からを上限の失敗にする。
    @Test func keepsWhatWasLoadedWhenTheQuotaRunsOut() throws {
        let ids = (0..<12).map { "m\($0)" }
        let quota = #"echo '{"error":{"code":403,"message":"Quota exceeded for quota metric"}}'; exit 1"#
        try setMail(ids, failure: #"case "$6" in *'"id":"m8"'*|*'"id":"m9"'*|*'"id":"m1'[01]'"'*) "# + quota + ";; esac")
        try store.fetch(plugin, nil, environment: environment)
        #expect(try store.entries().count == 8 && store.status("gmail").error == nil)
        #expect(try calls("list").count == 1)

        try setMail(ids)
        try store.fetch(plugin, nil, environment: environment, force: true)
        #expect(try store.entries().count == 12)

        try setMail(ids + ["new"], failure: quota)
        let error = #expect(throws: ToddError.self) { try store.fetch(plugin, nil, environment: environment, force: true) }
        #expect(error?.message.contains("利用上限") == true)
    }

    @Test func explainsHowToSignIn() throws {
        try setMail([], failure: "exit 2")
        let error = #expect(throws: ToddError.self) { try store.fetch(plugin, nil, environment: environment) }
        #expect(error?.message.contains("gws auth login") == true)
    }
}
