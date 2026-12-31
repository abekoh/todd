import Foundation
import Testing
@testable import ToddCore

/// データのフォルダを共有する、2台のMac。
@Suite final class SettingsMigrationTests {
    private struct Mac {
        let store: TaskStore
        let defaults: UserDefaults
        let suite = "todd-migration-\(UUIDv7.generate())"
        var settings: URL { ToddPaths.protectedSettings(store.paths.localRoot) }
        var selection: TerminalSelection { TerminalSelection(tasks: store) }

        init(_ root: URL, _ name: String) throws {
            store = try TaskStore(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: name)))
            defaults = UserDefaults(suiteName: suite)!
            for id in ["gmail", "github", "slack"] {
                let folder = store.paths.plugins.appending(path: id, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try "{id: \(id), name: x, version: '1', protocolVersion: 1, icon: x, executable: ./run}"
                    .write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
                FileManager.default.createFile(atPath: folder.appending(path: "run").path, contents: Data(), attributes: [.posixPermissions: 0o755])
            }
        }

        func write(_ name: String, _ json: String) throws {
            try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
            try json.write(to: settings.appending(path: name), atomically: true, encoding: .utf8)
        }

        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: settings.appending(path: name).path) }
        func migrate() throws { try SettingsMigration(tasks: store, defaults: defaults).run() }
        func enabled(_ id: String) throws -> Bool? { try store.configuration().plugins[id]?.enabled }
    }

    private let root = URL.temporaryDirectory.appending(path: "todd-migration-\(UUIDv7.generate())", directoryHint: .isDirectory)
    private let a, b: Mac

    init() throws { (a, b) = (try Mac(root, "a"), try Mac(root, "b")) }

    deinit {
        for mac in [a, b] { mac.defaults.removePersistentDomain(forName: mac.suite) }
        try? FileManager.default.removeItem(at: root)
    }

    @Test func movesOnceAndKeepsWhatTheFirstMacWrote() throws {
        try a.store.updateConfiguration { $0.plugins["slack"] = PluginConfiguration(settings: ["query": "changed"]) }
        try a.write("plugins.json", #"{"gmail":{},"slack":{"query":"approved"}}"#)
        try a.write("terminal.json", #"{"plugin":"other","settings":{}}"#)
        a.defaults.set("Context,Frontmatter", forKey: "collapsedSections")
        a.defaults.set(["group:later"], forKey: "collapsedRows")
        a.defaults.set(false, forKey: "showsTimeline")
        try a.migrate()
        // 承認したあとで設定が変わったものは、有効にしない。
        #expect(try a.enabled("gmail") == true && a.enabled("slack") == false && a.enabled("github") == false)
        var configuration = try a.store.configuration()
        #expect(configuration.terminal == "other" && configuration.plugins["slack"]?.settings == ["query": "changed"])
        #expect(configuration.layout.collapsedSections == ["Context", "Frontmatter"])
        #expect(configuration.layout.collapsedRows == ["group:later"] && configuration.layout.showTimeline == false)
        #expect(!a.exists("plugins.json") && !a.exists("terminal.json") && a.defaults.object(forKey: "collapsedRows") == nil)

        try b.write("plugins.json", #"{"github":{}}"#)
        try b.write("terminal.json", #"{"plugin":"hc","settings":{}}"#)
        b.defaults.set(true, forKey: "showsTimeline")
        try b.migrate()
        #expect(try b.store.configuration() == configuration)
        // Bで動いているAIは、起動したツールで止められる。
        #expect(try b.selection.current().plugin == "hc" && b.selection.configured().plugin == "other")

        try a.store.enablePlugin("gmail", false)
        configuration = try a.store.configuration()
        for mac in [a, b] { try mac.migrate() }
        #expect(try a.store.configuration() == configuration)
    }

    @Test func writesNothingOnANewMac() throws {
        try a.migrate()
        #expect(try a.store.configuration() == Configuration() && !a.selection.hasRecord())
        #expect(!FileManager.default.fileExists(atPath: a.store.paths.config.path))
    }

    @Test func assumesTheStandardToolForAgentsOfTheOldVersion() throws {
        try ChatStore(paths: a.store.paths).ensureResident(agent: .claude)
        try b.store.updateConfiguration { $0.terminal = "other" }
        try a.migrate()
        #expect(try a.selection.current().plugin == "hc" && a.selection.configured().plugin == "other")
        // 切り替えたあとは、また使用中とはしない。
        try a.selection.release()
        try a.migrate()
        #expect(try a.selection.current().plugin == "other")
    }

    @Test func keepsTheOldRecordsWhenTheFileCannotBeWritten() throws {
        try a.write("plugins.json", #"{"gmail":{}}"#)
        a.defaults.set(false, forKey: "showsTimeline")
        try FileManager.default.createDirectory(at: a.store.paths.dataRoot, withIntermediateDirectories: true)
        try "agent: unknown\n".write(to: a.store.paths.config, atomically: true, encoding: .utf8)
        #expect(throws: ToddError.self) { try a.migrate() }
        #expect(a.exists("plugins.json") && a.defaults.object(forKey: "showsTimeline") != nil)
    }

    @Test func sharedSettingsSurviveOtherChanges() throws {
        try a.store.updateConfiguration {
            $0.plugins["gmail"] = PluginConfiguration(enabled: true, settings: ["query": "x"])
            $0.layout.collapsedSections = []
            $0.layout.collapsedRows = ["day:2026-01-01", "group:done"]
        }
        try b.store.updateConfiguration { $0.plugins["github"] = PluginConfiguration(enabled: false) }
        try b.store.updateConfiguration { $0.layout.showTimeline = false }
        let read = try a.store.configuration()
        #expect(read.plugins == ["gmail": PluginConfiguration(enabled: true, settings: ["query": "x"]), "github": PluginConfiguration(enabled: false)])
        #expect(read.layout.collapsedSections == [] && read.layout.collapsedRows == ["day:2026-01-01", "group:done"] && read.layout.showTimeline == false)
    }
}
