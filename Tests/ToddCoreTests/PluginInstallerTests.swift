import Foundation
import Testing
@testable import ToddCore

@Suite struct PluginInstallerTests {
    let root = URL.temporaryDirectory.appending(path: "todd-install-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let paths: ToddPaths
    let tasks: TaskStore
    var installer: PluginInstaller { PluginInstaller(tasks: tasks) }
    var work: URL { root.appending(path: "work", directoryHint: .isDirectory) }

    init() throws {
        paths = ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local"))
        tasks = try TaskStore(paths: paths)
    }

    /// 取り込み元のフォルダを作る。
    private func write(_ folder: String, id: String, version: String = "1.0.0", manifest: String = "", script: String = "echo '{\"items\":[]}'") throws {
        let folder = work.appending(path: folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "id: \(id)\nname: \(id)\nversion: '\(version)'\nprotocolVersion: 1\nicon: star\nexecutable: ./run\n\(manifest)\n"
            .write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        let run = folder.appending(path: "run")
        try "#!/bin/sh\n\(script)\n".write(to: run, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path)
    }

    private func find(_ folder: String = "") throws -> [PluginInstaller.Candidate] { try installer.candidates(in: work.appending(path: folder, directoryHint: .isDirectory)) }
    private var catalog: PluginCatalog { PluginCatalog(folders: [paths.plugins]) }
    /// 置き場所に、途中のものが残っていないか
    private var leftovers: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: ToddPaths.protectedSettings(paths.localRoot).path)) ?? []).filter { $0.contains("staging") } }

    @Test func installsOneOrMany() throws {
        try write("repository-name", id: "one")
        #expect(throws: ToddError.self) { try find("missing") }
        // フォルダの名前が違っても、idの名前で置く。
        try installer.install(#require(find("repository-name").first))
        #expect(catalog.plugins.map(\.id) == ["one"] && catalog.problems.isEmpty && leftovers.isEmpty)
        #expect(installer.source(of: "one")?.lastPathComponent == "repository-name")
        #expect(try tasks.configuration().plugins["one"] == nil)

        try write("two", id: "two")
        try write("two-copy", id: "two")
        try write("gmail", id: "gmail")
        try write("nested/deep", id: "deep")
        try FileManager.default.createDirectory(at: work.appending(path: "broken"), withIntermediateDirectories: true)
        try "id: [".write(to: work.appending(path: "broken/plugin.yaml"), atomically: true, encoding: .utf8)
        let found = try find()
        #expect(found.map(\.folder.lastPathComponent) == ["broken", "gmail", "repository-name", "two", "two-copy"])
        #expect(found.map(\.canInstall) == [false, false, true, true, false])
        #expect(throws: ToddError.self) { try installer.install(found[0]) }
        for candidate in found where candidate.canInstall { try installer.install(candidate) }
        #expect(catalog.plugins.map(\.id) == ["one", "two"])
        // 取り込んだ場所からは取り込まない。
        #expect(try installer.candidates(in: paths.plugins).allSatisfy { !$0.canInstall })
    }

    @Test func updatesFromTheRecordedFolder() throws {
        try write("one", id: "one")
        try installer.install(#require(find("one").first))
        try tasks.updateConfiguration { $0.plugins["one"] = PluginConfiguration(enabled: true, settings: ["a": "b"]) }
        try write("one", id: "one", version: "2.0.0")
        try "x".write(to: paths.plugins.appending(path: "one/old"), atomically: true, encoding: .utf8)

        let source = try #require(installer.source(of: "one")), update = try installer.update(of: "one", from: source)
        #expect(update.version == "1.0.0 → 2.0.0" && update.notice?.contains("新しい版") == true)
        try installer.install(update)
        #expect(catalog["one"]?.displayVersion == "2.0.0")
        #expect(!FileManager.default.fileExists(atPath: paths.plugins.appending(path: "one/old").path))
        #expect(try tasks.configuration().plugins["one"] == PluginConfiguration(enabled: true, settings: ["a": "b"]))

        // idが同じだけの別のものなら、入れ替わる相手も見せる。
        try write("another", id: "one", manifest: "")
        let manifest = work.appending(path: "another/plugin.yaml")
        try String(contentsOf: manifest, encoding: .utf8).replacing("name: one", with: "name: 別のもの").write(to: manifest, atomically: true, encoding: .utf8)
        #expect(try find("another").first?.notice?.contains("「one」") == true)
        try FileManager.default.removeItem(at: work.appending(path: "another"))

        // 取り込み元がなくなったら、選び直した場所から探す。
        try FileManager.default.moveItem(at: source, to: work.appending(path: "moved"))
        #expect(installer.source(of: "one") == nil)
        #expect(try installer.update(of: "one", from: work).folder.lastPathComponent == "moved")
        #expect(throws: ToddError.self) { try installer.update(of: "other", from: work) }
    }

    @Test func keepsThePreviousVersionWhenInstallingFails() throws {
        try write("one", id: "one")
        try installer.install(#require(find("one").first))
        try write("one", id: "one", version: "2.0.0")
        let candidate = try #require(find("one").first)
        // 確認したあとに、内容が変わった。
        try write("one", id: "one", version: "3.0.0", manifest: "requires: [other]")
        #expect(throws: ToddError.self) { try installer.install(candidate) }
        #expect(catalog["one"]?.displayVersion == "1.0.0" && leftovers.isEmpty)
        try FileManager.default.removeItem(at: work.appending(path: "one/run"))
        #expect(throws: ToddError.self) { try installer.install(candidate) }
        #expect(catalog["one"]?.displayVersion == "1.0.0" && catalog.problems.isEmpty && leftovers.isEmpty)
    }

    @Test func removesOnlyWhatIsNotInUse() throws {
        try write("one", id: "one")
        try write("tool", id: "tool", manifest: "kind: terminal")
        for candidate in try find() { try installer.install(candidate) }
        let store = try TimelineStore(paths: paths)
        try store.save(FetchResult(items: [FetchedItem(externalId: "1", occurredAt: Date(), title: "件名", summary: nil, author: nil, url: nil)], cursor: nil, hasMore: false), "one")
        try tasks.enablePlugin("one", true)
        try tasks.updateConfiguration { $0.terminal = "tool" }
        #expect(throws: ToddError.self) { try installer.remove("tool") }
        // 使用中の端末のプラグインは、別の種類に置き換えられない。
        try write("tool", id: "tool")
        #expect(try find("tool").first?.canInstall == false)
        try tasks.updateConfiguration { $0.terminal = nil }
        try installer.remove("tool")

        try installer.remove("one")
        #expect(catalog.plugins.isEmpty && installer.source(of: "one") == nil && leftovers.isEmpty)
        #expect(try store.entries().count == 1 && tasks.configuration().plugins["one"]?.enabled == true)
        // もう一度取り込むと、共有の設定のとおりに動き始めるので、先に知らせる。
        #expect(try find("one").first?.notice != nil)
        for id in ["one", "gmail", "../local", ""] { #expect(throws: ToddError.self) { try installer.remove(id) } }
        #expect(FileManager.default.fileExists(atPath: paths.localRoot.path))
    }
}
