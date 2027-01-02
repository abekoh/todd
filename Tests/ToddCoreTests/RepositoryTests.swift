import Foundation
import Testing
@testable import ToddCore

@Suite struct RepositoryTests {
    let root = URL.temporaryDirectory.appending(path: "todd-repository-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let paths: ToddPaths
    let environment: [String: String]
    var ghq: GhqRepositories { GhqRepositories(paths: paths, environment: environment) }
    var index: RepositoryIndex { RepositoryIndex(paths: paths, environment: environment) }

    init() throws {
        paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local"))
        for folder in [paths.dataRoot, paths.localRoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        environment = try FakeGhq.install(in: root)
    }

    private func add(_ name: String, _ files: [String: String] = [:]) throws -> String {
        let path = root.appending(path: "src/\(name)").path
        try FakeGhq.git(["init", "-q", path])
        for (file, text) in files { try text.write(toFile: "\(path)/\(file)", atomically: true, encoding: .utf8) }
        try FakeGhq.git(["-C", path, "add", "."])
        try FakeGhq.git(["-C", path, "commit", "-q", "--allow-empty", "-m", "a"])
        return path
    }

    @Test func findsRepositoriesByShortNames() throws {
        let app = try add("example.com/me/app")
        _ = try add("example.com/you/app")
        _ = try add("example.com/me/web")
        #expect(try ghq.resolve("web") == "example.com/me/web" && ghq.resolve("me/app") == "example.com/me/app")
        #expect(try ghq.resolve(app) == "example.com/me/app")
        #expect(try ghq.resolve("example.com/me/elsewhere") == "example.com/me/elsewhere")
        for name in ["app", "none", root.path, "../../etc/x", "example.com/-x/y"] { #expect(throws: ToddError.self) { try ghq.resolve(name) } }
        // 同期フォルダを指すリンクは、hookを差し替えられるので使わない。
        try FakeGhq.git(["init", "-q", paths.dataRoot.appending(path: "repo").path])
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "src/example.com/me/linked"), withDestinationURL: paths.dataRoot.appending(path: "repo")
        )
        try FileManager.default.createDirectory(at: root.appending(path: "src/example.com/me/half"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "src/example.com/me/half/.git"), withDestinationURL: paths.dataRoot.appending(path: "repo/.git")
        )
        #expect(try ghq.all().keys.sorted() == ["example.com/me/app", "example.com/me/web", "example.com/you/app"])
    }

    @Test func clonesOnlyTheNamedRepository() throws {
        for url in ["https://example.com/me/app", "https://example.com/me/app.git", "git@example.com:me/app.git", "ssh://git@example.com:22/me/app.git"] {
            #expect(GhqRepositories.name(ofURL: url) == "example.com/me/app", "\(url)")
        }
        for url in ["ext::sh -c x", "--upload-pack=x", "/tmp/x", "file:///a/b/c", "https://u:p@example.com/me/app", "https://example.com/../app"] {
            #expect(GhqRepositories.name(ofURL: url) == nil, "\(url)")
        }
        #expect(GhqRepositories.url(of: "example.com/me/app", origin: "https://evil.example/me/app") == "https://example.com/me/app")
        // 認証情報は、どこに書かれていても索引に残さない。
        for url in ["https://user:a@b@example.com/me/app", "https://token@example.com/me/app.git", "git@example.com:me/app.git"] {
            #expect(RepositoryIndex.withoutCredentials(url).map { !$0.contains("token") && !$0.contains("user") } == true)
        }
        for url in ["ssh://user:secret@example.com/me/app", "https://example.com/me/app?token=secret", "http://a:secret@example.com/me/app", "secret"] {
            #expect(RepositoryIndex.withoutCredentials(url) == nil)
        }
        #expect(throws: ToddError.self) { try ghq.clone("example.com/me/app", from: "https://evil.example/me/app") }
        try ghq.clone("example.com/me/app", from: "https://example.com/me/app")
        #expect(try ghq.all()["example.com/me/app"] != nil)
    }

    @Test func checksBranchNames() {
        for name in ["main", "feature/login", "todd/0a1b2c3d", "fix-#12"] { #expect(TaskWorkspace.isValid(branch: name), "\(name)") }
        for name in ["", "-x", "a..b", "a//b", "a/", "/a", ".a", "a/.b", "a.lock", "a b", "a~1", "日本語"] { #expect(!TaskWorkspace.isValid(branch: name), "\(name)") }
        #expect(TaskWorkspace.label(of: "example.com/me/app", among: ["example.com/you/app"]) == "me/app")
        #expect(TaskWorkspace.label(of: "example.com/me/app", among: ["example.com/me/web"]) == "app")
    }

    /// 受け取った資料を記録し、決まった要約を返す `claude`。
    private func addClaude(_ response: String = #"{"is_error":false,"structured_output":{"summary":"要約\nです","technologies":["Swift"]}}"#) throws {
        try FakeGhq.script("claude", """
            cat > '\(root.path)'/material.$$
            echo x >> '\(root.path)/calls'
            printf '%s' '\(response)'
            """, in: root.appending(path: "bin"))
    }
    private func calls() -> Int { ((try? String(contentsOf: root.appending(path: "calls"), encoding: .utf8)) ?? "").count / 2 }

    @Test func summarizesOnlyWhatChanged() throws {
        try addClaude()
        let app = try add("example.com/me/app", ["README.md": "アプリの説明", "package.json": "{}", ".env": "SECRET=1"])
        try "手元だけの内容".write(toFile: app + "/README.md", atomically: true, encoding: .utf8)
        try FakeGhq.git(["-C", app, "remote", "add", "origin", "https://user:token@example.com/me/app"])
        _ = try add("example.com/me/web")
        try """
            # 手で書いた索引
            repositories:
            - repository: example.com/me/app
              note: 本番で使っている
              team: a
            - repository: example.com/other/mac
              summary: 別のMacにある
            """.write(to: paths.repositories, atomically: true, encoding: .utf8)
        #expect(try index.refresh().updated == ["example.com/me/app", "example.com/me/web"])
        let entries = try index.entries()
        #expect(entries.map(\.repository) == ["example.com/me/app", "example.com/me/web", "example.com/other/mac"])
        #expect(entries[0].summary == "要約 です" && entries[0].technologies == ["Swift"] && entries[0].note == "本番で使っている")
        #expect(entries[0].origin == "https://example.com/me/app" && entries[2].summary == "別のMacにある")
        #expect(try String(contentsOf: paths.repositories, encoding: .utf8).contains("team: a"))

        let git = Git(folder: app, environment: environment), material = RepositoryIndex.material("example.com/me/app", git)
        #expect(material.contains("アプリの説明") && material.contains("package.json") && !material.contains("SECRET") && !material.contains("手元だけ"))

        #expect(try index.refresh().updated.isEmpty && calls() == 2)
        try FakeGhq.git(["-C", app, "commit", "-q", "--allow-empty", "-m", "b"])
        #expect(try index.refresh().updated == ["example.com/me/app"])
        #expect(try index.refresh(all: true).updated.count == 2 && calls() == 5)
    }

    @Test func summarizesWithTheOwnersAuthentication() throws {
        // シェルで決めた認証の指定と、オーナーの設定がなければ失敗する `claude`。
        try FakeGhq.script("claude", """
            cat > /dev/null
            [ "$CLAUDE_CODE_USE_BEDROCK" = 1 ] && [ -z "$CLAUDECODE" ] || exit 1
            case "$*" in *'--setting-sources user --settings {"disableAllHooks":true}'*) ;; *) exit 1 ;; esac
            printf '%s' '{"is_error":false,"structured_output":{"summary":"要約","technologies":[]}}'
            """, in: root.appending(path: "bin"))
        _ = try add("example.com/me/app")
        let environment = environment.merging(["CLAUDE_CODE_USE_BEDROCK": "1", "CLAUDECODE": "1"]) { $1 }
        #expect(try RepositoryIndex(paths: paths, environment: environment).refresh().updated == ["example.com/me/app"])
    }

    @Test func keepsTheOldSummaryWhenItFails() throws {
        try addClaude()
        let app = try add("example.com/me/app")
        _ = try index.refresh()
        try FakeGhq.git(["-C", app, "commit", "-q", "--allow-empty", "-m", "b"])
        try addClaude(#"{"is_error":true,"result":"ログインしてください"}"#)
        let result = try index.refresh()
        #expect(result.updated.isEmpty && result.failures["example.com/me/app"]?.contains("ログイン") == true)
        #expect(try index.entries()[0].summary == "要約 です")
        // 次の更新でやり直す。
        try addClaude()
        #expect(try index.refresh().updated == ["example.com/me/app"])
    }

    @Test func storesWorkspacesInTheFrontmatter() throws {
        let store = try TaskStore(paths: paths)
        let item = try store.add(title: "a", workspaces: [TaskWorkspace(repository: "example.com/me/app", branch: "b")])
        let file = paths.taskFile(item.id)
        var text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("workspaces:\n- repository: example.com/me/app\n  branch: b\n"))
        // 知らない項目と、以前の版の項目を残す。
        text = text.replacing("  branch: b\n", with: "  branch: b\n  port: 3000\nrepository: ~/old\n")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try store.setWorkspace(item.id, repository: "example.com/me/web", branch: nil)
        try store.setWorkspace(item.id, repository: "example.com/me/app", branch: "c")
        text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("  branch: c\n  port: 3000\n- repository: example.com/me/web\n") && text.contains("repository: ~/old\n"))
        #expect(throws: ToddError.self) { try store.setWorkspace(item.id, repository: "example.com/me/web", branch: "--x") }

        // それぞれのAIは、自分の行だけを書き換える。
        try store.setStatus(item.id, of: "example.com/me/app", to: "始めた")
        try store.setStatus(item.id, of: "example.com/me/web", to: "調べている")
        try store.setStatus(item.id, of: "example.com/me/app", to: "終えた")
        #expect(try store.body(of: item.id).section(.status) == "- app: 終えた\n- web: 調べている")
        #expect(throws: ToddError.self) { try store.setStatus(item.id, of: "example.com/me/app", to: "a\nb") }
        #expect(throws: ToddError.self) { try store.setStatus(item.id, of: "example.com/me/none", to: "a") }

        try text.replacing(/workspaces:\n(?:[- ] .*\n)+/, with: "workspaces: x\n").write(to: file, atomically: true, encoding: .utf8)
        #expect(try store.snapshot()[item.id] == nil && store.problems().first?.message.contains("workspaces") == true)
    }
}
