import Foundation
import Testing
@testable import ToddCore

@Suite struct TimelineTests {
    let root = URL.temporaryDirectory.appending(path: "todd-timeline-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let paths: ToddPaths

    init() throws {
        paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local"))
    }

    @Test func logsFollowTasksAndKeepFavorites() throws {
        let clock = SyncTests.Clock()
        let tasks = try TaskStore(paths: paths, now: { clock.now })
        let store = try TimelineStore(paths: paths, now: { clock.now })
        let id = try tasks.add(title: "元").id
        for _ in 0..<2 { try tasks.addLog(id, from: "Herdr", "開始") }
        try tasks.addLog(id, from: "GitHub", "PR")
        try tasks.addLog(id, from: "見本", "通知")
        func load() throws -> Bool {
            try store.importLogs(from: tasks, snapshot: tasks.snapshot(), excluding: ["見本"])
        }
        func entries() throws -> [TimelineEntry] { try store.entries(snapshot: tasks.snapshot()) }
        #expect(try load())
        #expect(try !load())
        let first = try entries()
        #expect(first.count == 3)
        #expect(first.allSatisfy { $0.sourceTaskID == id && $0.url == nil })
        #expect(first.filter { $0.author == "Herdr" && $0.summary == "開始" }.count == 2)
        let favorite = try #require(first.first)
        try store.setFavorite(favorite.id, true)
        try tasks.edit(id, .init(title: "新"))
        #expect(try load())
        #expect(try entries().allSatisfy { $0.title == "新" })
        try tasks.delete(id)
        #expect(try entries().isEmpty)
        _ = try tasks.restore(id)
        #expect(try entries().count == 3)
        clock.advance(TimelineStore.retention + 120)
        try store.removeExpired()
        #expect(try !load())
        #expect(try entries().map(\.id) == [favorite.id])
        #expect(throws: ToddError.self) { try plugin("", id: "todd") }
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

        // 件名に記号があっても、リンクは元の項目を指す。
        let tasks = try TaskStore(paths: paths)
        let task = try store.addTask(from: a, to: tasks)
        #expect(try store.resolve(a.id).task == task.id)
        let links = try tasks.body(of: task.id).referenceLinks
        #expect(links.map(\.url?.absoluteString) == ["https://example.com/a"] && links.map(\.title) == [a.title])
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

        // 画像も、フォルダの中にあるものだけを使う。
        _ = try? plugin("", id: "image", manifest: "iconImage: ../sample/plugin.yaml")

        let catalog = PluginCatalog(folders: [paths.plugins])
        #expect(catalog.plugins == [good] && good.iconImage == nil)
        #expect(catalog.problems.count == 3)
        #expect(catalog.plugin(for: URL(string: "https://mail.example.com/1")!)?.label(for: URL(string: "https://mail.example.com/1")!) == "Mail")
        #expect(catalog.plugin(for: URL(string: "https://example.com/https://mail.example.com/")!) == nil)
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

/// 同梱のGitHubプラグインを、`gh` の代わりのスクリプトで動かす。
@Suite struct GitHubPluginTests {
    let root = URL.temporaryDirectory.appending(path: "todd-github-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let store: TimelineStore
    let plugin: Plugin
    let environment: [String: String]

    init() throws {
        let manager = FileManager.default
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appending(path: "plugins/github", directoryHint: .isDirectory), bin = root.appending(path: "bin")
        try manager.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try manager.copyItem(at: repository.appending(path: "Plugins/github"), to: folder)
        let built = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "github-plugin")
        try manager.copyItem(at: built, to: folder.appending(path: "github-plugin"))
        plugin = try Plugin(folder: folder)
        store = try TimelineStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
    }

    private final class Marker {}

    private func subject(_ number: Int, _ events: String = "", type: String = "PullRequest", age: TimeInterval = 60) -> String {
        """
        {"__typename":"\(type)","number":\(number),"title":"件名 \(number)","url":"https://github.com/o/r/issues/\(number)",
        "updatedAt":"\(Date(timeIntervalSinceNow: -age).formatted(.iso8601))","bodyText":"本文","author":{"login":"author"},
        "repository":{"nameWithOwner":"o/r"},"timelineItems":{"nodes":[\(events)]}}
        """
    }

    /// `pages` を順に返す `gh`。queryを除いた引数を1行ずつ記録する。
    private func setPages(_ pages: [[String]], errors: String = "", status: Int = 0) throws {
        for (index, nodes) in pages.enumerated() {
            let next = index + 1 < pages.count
            try """
                {"data":{"search":{"pageInfo":{"hasNextPage":\(next),"endCursor":"p\(index + 1)"},"nodes":[\(nodes.joined(separator: ","))]}}\(errors)}
                """.write(to: root.appending(path: "p\(index).json"), atomically: true, encoding: .utf8)
        }
        try setScript("""
            page=p0
            for argument in "$@"; do case "$argument" in page=*) page=${argument#page=} ;; esac; done
            cat '\(root.path)'/$page.json; exit \(status)
            """)
    }

    private func setScript(_ script: String) throws {
        let gh = root.appending(path: "bin/gh")
        try """
            #!/bin/sh
            for argument in "$@"; do case "$argument" in query=*) ;; *) printf '%s ' "$argument" ;; esac; done >> '\(root.path)/log'
            echo >> '\(root.path)/log'
            \(script)
            """.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
    }

    private func calls() throws -> [String] {
        try String(contentsOf: root.appending(path: "log"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func fetch(_ settings: [String: String] = [:]) throws {
        try store.fetch(plugin, PluginConfiguration(settings: settings), environment: environment, force: true)
    }

    @Test func showsTheLatestEvent() throws {
        let merged = #"{"__typename":"MergedEvent","actor":{"login":"m"}},{"__typename":"ClosedEvent","actor":{"login":"m"}}"#
        let review = #"{"__typename":"PullRequestReview","state":"CHANGES_REQUESTED","bodyText":"","author":{"login":"r"},"comments":{"nodes":[{"bodyText":"ここ"}]}}"#
        let pending = #"{"__typename":"PullRequestReview","state":"PENDING","bodyText":"書きかけ","author":{"login":"me"}}"#
        let commit = #"{"__typename":"PullRequestCommit","commit":{"messageHeadline":"fix","author":{"name":"n","user":null}}}"#
        let comment = #"{"__typename":"IssueComment","bodyText":"こんにちは","author":null}"#
        try setPages([[
            subject(1, merged), subject(2, "\(review),\(pending)"), subject(3, commit), subject(4, comment, type: "Issue"), subject(5, type: "Issue"), "null",
        ]])
        try fetch()
        let entries = Dictionary(uniqueKeysWithValues: try store.entries().map { ($0.title, $0) })
        #expect(entries.count == 5)
        #expect(entries["件名 1"]?.summary == "o/r#1(PR) マージ" && entries["件名 1"]?.author == "m")
        #expect(entries["件名 2"]?.summary == "o/r#2(PR) 変更を依頼\nここ" && entries["件名 2"]?.author == "r")
        #expect(entries["件名 3"]?.summary == "o/r#3(PR) コミットを追加\nfix" && entries["件名 3"]?.author == "n")
        #expect(entries["件名 4"]?.summary == "o/r#4(Issue) コメント\nこんにちは" && entries["件名 4"]?.author == nil)
        #expect(entries["件名 5"]?.summary == "o/r#5(Issue) 作成\n本文" && entries["件名 5"]?.author == "author")
        #expect(plugin.iconImage?.lastPathComponent == "github.svg")
        #expect(entries["件名 5"]?.url == "https://github.com/o/r/issues/5")
    }

    /// 節目の出来事を加えたPR
    private func pullRequest(_ number: Int, _ milestones: String = "", reviews: String = "", branch: String = "feature", head: String = "o/r", created: Date) -> String {
        let extra = """
            ,"createdAt":"\(created.formatted(.iso8601))","headRefName":"\(branch)","headRepository":{"nameWithOwner":"\(head)"},
            "milestones":{"nodes":[\(milestones)]},"reviews":{"nodes":[\(reviews)]}}
            """
        return String(subject(number).trimmingCharacters(in: .whitespacesAndNewlines).dropLast()).replacing("/issues/", with: "/pull/") + extra
    }

    @Test func writesMilestonesToTheLogsOfRelatedTasks() throws {
        let tasks = try TaskStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        let workspace = [TaskWorkspace(repository: "github.com/O/r", branch: "feature")]
        let made = try tasks.add(title: "ブランチが一致", workspaces: workspace).id
        let linked = try tasks.add(title: "登録した").id
        let other = try tasks.add(title: "無関係", workspaces: [TaskWorkspace(repository: "github.com/o/r", branch: "other")]).id
        func record() throws { try store.recordEvents(in: tasks) { _ in "GitHub" } }
        func logs(_ id: String) throws -> [LogEntry] { try tasks.body(of: id).logs.filter { $0.from == "GitHub" } }
        func texts(_ id: String) throws -> [String] { try logs(id).map { $0.detail.replacing(/\(https[^)]*\)/, with: "") } }

        // 2件目は、同じ名前のブランチを前に使った終わったPR。3件目は、他人のforkにある同じ名前のブランチ。
        let now = Date().addingTimeInterval(5), at = now.formatted(.iso8601), old = now.addingTimeInterval(-10 * 24 * 3600)
        let url = "https://github.com/o/r/pull/1"
        let milestones = """
            {"__typename":"MergedEvent","id":"m","url":"\(url)#event-2","createdAt":"\(at)","actor":{"login":"me"}},
            {"__typename":"ClosedEvent","id":"c","url":"\(url)#event-3","createdAt":"\(at)","actor":{"login":"me"}}
            """
        let review = #"{"__typename":"PullRequestReview","id":"r","url":"\#(url)#pullrequestreview-1","state":"APPROVED","submittedAt":"\#(at)","author":{"login":"bob"}}"#
        try setPages([[
            pullRequest(1, milestones, reviews: review, created: now), pullRequest(2, created: old), pullRequest(3, head: "x/r", created: now),
            // このブランチから、他人のforkに出されたPR
            pullRequest(4, created: now).replacing("github.com/o/r/pull", with: "github.com/x/r/pull"),
        ]])
        try fetch()
        try record()
        #expect(try tasks.snapshot()[made]?.github == [url])
        #expect(try Set(texts(made)) == ["[PR r#1] を作成した(author)", "[PR r#1] を承認した(bob)", "[PR r#1] をマージした(me)"])
        #expect(try logs(linked).isEmpty && logs(other).isEmpty && tasks.snapshot()[other]?.github == [])

        // 取得し直しても、ほかのMacのように記録がなくても、二重には書かない。
        let before = try tasks.body(of: made)
        try record()
        let second = try TimelineStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local2")))
        try second.fetch(plugin, nil, environment: environment, force: true)
        try second.recordEvents(in: tasks) { _ in "GitHub" }
        #expect(try tasks.body(of: made) == before)

        // あとから登録しても、それまでの出来事を日時の順に書く。
        try tasks.addGitHub(linked, url: "https://github.com/o/r/pull/2/files")
        try tasks.addGitHub(linked, url: "https://github.com/O/R/pull/2")
        try record()
        #expect(try tasks.snapshot()[linked]?.github == ["https://github.com/o/r/pull/2"])
        #expect(try tasks.body(of: linked).logs.map(\.from) == ["GitHub", "TODD"])

        // オーナーが登録を外したら、ブランチが一致していても戻さない。
        try tasks.removeGitHub(made, url: url)
        try record()
        #expect(try tasks.snapshot()[made]?.github == [])
        #expect(throws: ToddError.self) { try tasks.addGitHub(made, url: "https://github.com/o/r") }
    }

    @Test func linksRegisteredOnesOnce() throws {
        let tasks = try TaskStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        func record() throws { try store.recordEvents(in: tasks) { _ in "GitHub" } }
        func links(_ id: String) throws -> [TaskBody.ReferenceLink] { try tasks.body(of: id).referenceLinks }
        func titles(_ id: String) throws -> [String] { try links(id).map(\.title) }
        let pull = "https://github.com/o/r/pull/", now = Date().addingTimeInterval(5)

        // 題名が未取得なら短い名前にし、同じものは重ねない。
        let id = try tasks.add(title: "登録").id
        try tasks.addGitHub(id, url: "https://github.com/O/R/pull/1/files")
        try tasks.addGitHub(id, url: pull + "1")
        try tasks.addLink(id, url: pull + "2/files", title: "参考")
        try tasks.addGitHub(id, url: pull + "2")
        try tasks.addGitHub(id, url: "https://github.com/o/r/issues/3")
        try record()
        #expect(try titles(id) == ["PR R#1", "参考", "Issue r#3"])

        // Frontmatterで加えたものだけをリンクにする。
        let edited = try tasks.add(title: "編集").id
        try tasks.addGitHub(edited, url: pull + "4")
        try tasks.deleteLink(edited, try #require(try links(edited).first))
        try tasks.saveFrontmatter(edited, "github:\n- \(pull)4/files\n- \(pull)5/files", base: "github:\n- \(pull)4")
        #expect(try links(edited).map { $0.url?.absoluteString } == [pull + "5"])

        // 題名が分かったら補う。オーナーが変えた題名と、書き足した文は残す。
        let renamed = try tasks.add(title: "題名を変えた").id
        try tasks.addGitHub(renamed, url: pull + "1")
        try tasks.updateLink(renamed, try #require(try links(renamed).first), url: pull + "1", title: "自分の題名")
        let noted = try tasks.add(title: "書き足した").id
        try tasks.addGitHub(noted, url: pull + "1")
        try tasks.setSection(noted, .links, to: "- [PR r#1](\(pull)1) あとで読む")
        let made = try tasks.add(title: "自動", workspaces: [TaskWorkspace(repository: "github.com/o/r", branch: "feature")]).id
        try setPages([[pullRequest(1, created: now)]])
        try fetch()
        try record()
        #expect(try titles(id) == ["PR R#1 件名 1", "参考", "Issue r#3"])
        #expect(try titles(renamed) == ["自分の題名"])
        #expect(try tasks.body(of: noted).section(.links) == "- [PR r#1 件名 1](\(pull)1) あとで読む")
        #expect(try titles(made) == ["PR r#1 件名 1"])

        // オーナーが消したリンクは戻さず、登録を外してもリンクは残す。
        try tasks.deleteLink(made, try #require(try links(made).first))
        try tasks.addGitHub(made, url: pull + "1")
        try record()
        #expect(try links(made).isEmpty && tasks.snapshot()[made]?.github == [pull + "1"])
        try tasks.removeGitHub(id, url: pull + "1")
        #expect(try titles(id).first == "PR R#1 件名 1")
    }

    @Test func ignoresEventsThatCannotBeTraced() {
        func event(_ id: String, _ subject: String = "https://github.com/o/r/pull/1", text: String = "をマージした") -> ExternalEvent? {
            ExternalEvent(id: id, subject: subject, label: "PR r#1", text: text, occurredAt: Date(), repository: nil, branch: nil).cleaned
        }
        #expect(event("https://github.com/o/r/pull/1#event-1") != nil)
        #expect(event("https://github.com/o/r/pull/1#a) [x](https://evil.example.com") == nil)
        #expect(event("https://github.com/o/r/pull/12#event-1") == nil)
        #expect(event("javascript:x#1", "javascript:x") == nil)
        #expect(event("https://github.com/o/r/pull/1#e", text: "\n") == nil)
        #expect(event("https://github.com/o/r/pull/1#e", text: "a\n---\nb")?.text == "a --- b")
    }

    @Test func movesUpdatedOnesToTheTop() throws {
        try setPages([[subject(1, age: 60), subject(2, age: 7200)]])
        try fetch()
        #expect(try store.entries().map(\.title) == ["件名 1", "件名 2"])
        let id = try #require(try store.entries().last?.id)
        try setPages([[subject(2, age: 0), subject(1, age: 60)]])
        try fetch()
        #expect(try store.entries().map(\.title) == ["件名 2", "件名 1"])
        #expect(try store.entries().first?.id == id)
    }

    @Test func readsEveryPageAndThenOnlyRecentUpdates() throws {
        try setPages([[subject(1)], [subject(2)], [subject(3)]])
        try fetch()
        #expect(try store.entries().count == 3)
        let first = try calls()
        #expect(first.count == 3 && !first[0].contains("page=") && first[1].contains("page=p1") && first[2].contains("page=p2"))
        // ページの途中で条件が変わると、続きの位置がずれる。
        func since(_ call: String) throws -> Date {
            try Date(String(try #require(call.firstMatch(of: /updated:>=(\S+)/)).1), strategy: .iso8601)
        }
        #expect(try since(first[0]) == since(first[2]))
        #expect(try abs(since(first[0]).timeIntervalSinceNow + 30 * 24 * 3600) < 60)
        try setPages([[]])
        try fetch()
        #expect(try abs(since(#require(calls().last)).timeIntervalSinceNow + 24 * 3600) < 60)
    }

    @Test func passesTheHostAndQueryToGh() throws {
        try setPages([[]])
        try fetch()
        #expect(try calls().last?.contains("api graphql --hostname github.com ") == true)
        #expect(try calls().last?.contains("search=(involves:@me OR review-requested:@me) updated:>=") == true)

        try fetch(["host": "ghe.example.com", "query": "author:@me"])
        #expect(try calls().last?.contains("--hostname ghe.example.com ") == true)
        // 接続先を変えたら、30日前から取り直す。
        let start = Date(timeIntervalSinceNow: -30 * 24 * 3600).formatted(.iso8601).prefix(10)
        #expect(try calls().last?.contains("search=(author:@me) updated:>=\(start)") == true)

        let count = try calls().count
        for host in ["https://ghe.example.com", "--help", "a b"] {
            #expect(throws: ToddError.self) { try fetch(["host": host]) }
        }
        #expect(try calls().count == count)
    }

    @Test func explainsFailures() throws {
        for (script, reason) in [
            ("exit 4", "gh auth login --hostname ghe.example.com"),
            ("echo 'gh: Bad credentials (HTTP 401)' >&2; exit 1", "gh auth login --hostname ghe.example.com"),
            (#"echo '{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}'; exit 1"#, "利用上限"),
            ("echo 'error connecting to ghe.example.com' >&2; exit 1", "error connecting"),
        ] {
            try setScript(script)
            let error = #expect(throws: ToddError.self) { try fetch(["host": "ghe.example.com"]) }
            #expect(error?.message.contains(reason) == true)
        }
        // 一部の組織だけ読めないときは、読めた分を使う。
        try setPages([["null", subject(1)]], errors: #","errors":[{"type":"FORBIDDEN","message":"SAML"}]"#, status: 1)
        try fetch(["host": "ghe.example.com"])
        #expect(try store.entries().count == 1)
    }
}
