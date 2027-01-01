import AppKit
import SwiftUI
import Testing
@testable import ToddCore
@testable import ToddUI

@MainActor
@Suite struct SettingsTests {
    let scratch: Scratch
    let model: AppModel
    var store: TaskStore { scratch.store }

    init() throws {
        scratch = try Scratch()
        let folder = scratch.store.paths.plugins.appending(path: "sample", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
            id: sample
            name: 見本
            version: 0.1.0
            protocolVersion: 1
            icon: envelope
            executable: ./run
            settings:
              - key: query
                label: 検索条件
                type: string
                default: in:inbox
            """.write(to: folder.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        let run = folder.appending(path: "run")
        try "#!/bin/sh\necho '{\"items\":[]}'\n".write(to: run, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: run.path)
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults, chat: ChatController(tasks: scratch.store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { ["PATH": "/usr/bin:/bin"] }),
            syncDelay: .milliseconds(100)
        )
    }

    @Test func changesAreWrittenToTheSharedFile() async throws {
        await model.start()
        model.configure { $0.appearance.theme = .ocean }
        #expect(await eventually { model.appearance.theme == .ocean })
        #expect(try store.configuration().appearance.theme == .ocean)

        model.moveGroups(from: [4], to: 0)
        #expect(await eventually { model.configuration.groups.first?.id == .builtIn(.later) })
        model.moveGroups(from: [0], to: 5)
        #expect(await eventually { model.configuration.groups.last?.id == .builtIn(.later) })
        #expect(model.configuration.groups.map(\.id) == BuiltInGroup.allCases.map(GroupID.builtIn))

        model.saveType(TypeDefinition(id: "trip", name: "旅行", icon: "airplane"), isNew: true)
        #expect(await eventually { model.typeDefinition("trip").name == "旅行" })
        model.saveType(TypeDefinition(id: "trip", name: "出張", icon: "airplane"), isNew: false)
        #expect(await eventually { model.typeDefinition("trip").name == "出張" })
        model.deleteType("trip")
        #expect(await eventually { model.configuration.customTypes.isEmpty })
        #expect(model.errorMessage == nil)
    }

    @Test func pluginsAreEnabledOnEveryMac() async throws {
        await model.start()
        defer { model.timeline.stop() }
        let plugin = try #require(model.timeline.catalog["sample"]), setting = try #require(plugin.manifest.settings?.first)
        #expect(setting.text(in: model.timeline.configuration(of: plugin)) == "in:inbox" && model.timeline.enabledPlugins.isEmpty)
        let other = try otherMac()
        try other.enablePlugin("sample", true)
        #expect(await eventually { model.timeline.enabledPlugins.contains(plugin) })
        model.setPlugin(plugin, "query", to: "is:unread")
        #expect(await eventually { (try? other.configuration().plugins["sample"]) == PluginConfiguration(enabled: true, settings: ["query": "is:unread"]) })
        #expect(model.timeline.enabledPlugins.contains(plugin))
        model.enable(plugin, false)
        #expect(await eventually { (try? other.configuration().plugins["sample"]?.enabled) == false && model.timeline.enabledPlugins.isEmpty })
    }

    /// 取り込み、更新、削除を、起動したまま一覧に反映する。CLIで変えたときは、通知で読み直す。
    @Test func installedPluginsAppearWithoutRelaunching() async throws {
        await model.start()
        defer { model.timeline.stop() }
        let source = scratch.root.appending(path: "work/extra", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        func write(_ id: String, _ version: String, _ manifest: String = "") throws {
            try? FileManager.default.removeItem(at: source)
            try FileManager.default.copyItem(at: store.paths.plugins.appending(path: "sample"), to: source)
            try "id: \(id)\nname: \(id)\nversion: \(version)\nprotocolVersion: 1\nicon: star\nexecutable: ./run\n\(manifest)"
                .write(to: source.appending(path: "plugin.yaml"), atomically: true, encoding: .utf8)
        }
        try write("extra", "0.1.0")
        await model.install(try #require(await model.findPlugins(in: source)).candidates)
        let plugin = try #require(model.timeline.catalog["extra"])
        #expect(model.timeline.disabledPlugins.contains(plugin))
        model.enable(plugin, true)
        #expect(await eventually { model.timeline.statuses["extra"]?.fetchedAt != nil })

        try write("extra", "0.2.0")
        let folder = try #require(await model.pluginSource("extra"))
        await model.install(try #require(await model.findPlugins(in: folder, updating: "extra")).candidates)
        #expect(model.timeline.catalog["extra"]?.displayVersion == "0.2.0")
        #expect(model.timeline.enabledPlugins.contains { $0.id == "extra" })

        model.timeline.filter = .plugin("extra")
        await model.removePlugin("extra")
        #expect(model.timeline.catalog["extra"] == nil && model.timeline.filter == .all && model.errorMessage == nil)

        // アプリの外で変えた。
        try write("tool", "0.1.0", "kind: terminal")
        let installer = PluginInstaller(tasks: store)
        try installer.install(try #require(installer.candidates(in: source).first))
        #expect(await eventually { model.chat.terminalPlugins.contains { $0.id == "tool" } })
        try installer.remove("tool")
        #expect(await eventually { model.chat.terminalPlugins.isEmpty })
    }

    private func otherMac() throws -> TaskStore {
        try TaskStore(paths: ToddPaths(dataRoot: store.paths.dataRoot, localRoot: scratch.root.appending(path: "other")))
    }

    @Test func headingsFoldTogether() {
        let all = Set(FixedSection.allCases.map(\.rawValue))
        model.toggleAllSections()
        #expect(model.collapsedSections == all.union(["Frontmatter"]))
        model.toggleAllSections()
        #expect(model.collapsedSections == ["Frontmatter"])
        model.collapseSections(["Frontmatter"], false)
        #expect(model.collapsedSections.isEmpty)
    }

    @Test func foldingIsSharedBetweenMacs() async throws {
        await model.start()
        let other = try otherMac()
        #expect(model.showsTimeline && model.collapsedSections == ["Frontmatter"] && model.collapsedRows == ["group:done"])
        model.showTimeline(false)
        model.toggleAllSections()
        model.collapseSections(["Goal"], false)
        // 画面はすぐに変わり、ファイルにはまとめて書く。
        #expect(!model.showsTimeline && !model.collapsedSections.contains("Goal") && model.collapsedSections.contains("Context"))
        #expect(try other.configuration().layout == LayoutConfiguration())
        // 書き込むのを待っている間にほかのMacが変えた分も残る。
        try other.updateConfiguration { $0.layout.collapsedRows = ["group:later"] }
        model.setRow("group:draft", isStored: true)
        #expect(await eventually { (try? other.configuration().layout.collapsedRows) == ["group:later", "group:draft"] })
        #expect(await eventually { model.collapsedRows == ["group:later", "group:draft"] })
        #expect(try other.configuration().layout.showTimeline == false && !model.showsTimeline)

        try other.updateConfiguration { $0.layout.showTimeline = true }
        #expect(await eventually { model.showsTimeline })
        // 終了する直前の操作も書き込む。
        model.showTimeline(false)
        await model.prepareToQuit()
        #expect(try other.configuration().layout.showTimeline == false && model.errorMessage == nil)
    }

    @Test func theFirstLaunchMovesTheSettingsOfThisMac() throws {
        scratch.defaults.set("", forKey: "collapsedSections")
        scratch.defaults.set(false, forKey: "showsTimeline")
        let model = try AppModel(
            store: store, defaults: scratch.defaults, chat: ChatController(tasks: store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: store.paths, loadEnvironment: { [:] })
        )
        #expect(!model.showsTimeline && model.collapsedSections.isEmpty && model.errorMessage == nil)
        #expect(scratch.defaults.object(forKey: "showsTimeline") == nil)
    }

    @Test func theAccentIsDrawnBehindTheTextOfTheSelectedRow() throws {
        let row = AccentRowView(accent: .systemGreen), cell = NSView()
        row.frame = NSRect(x: 0, y: 0, width: 200, height: 30)
        row.subviews = [NSVisualEffectView(), cell]
        (row.isSelected, row.isEmphasized) = (true, true)
        row.layoutSubtreeIfNeeded()
        #expect(!row.highlight.isHidden)
        #expect(try #require(row.subviews.firstIndex(of: row.highlight)) < #require(row.subviews.firstIndex(of: cell)))
        row.accent = nil
        #expect(row.highlight.isHidden)
    }

    @Test func fixedPalettesColorEveryPart() async throws {
        await model.start()
        model.configure { $0.appearance.theme = .latte }
        #expect(await eventually { model.appearance.theme == .latte })
        let latte = model.appearance
        #expect(latte.systemAppearance?.name == .aqua && latte.selection == HexColor("#8839EF")?.color)
        var overridden = latte
        overridden.accent = .green
        #expect(overridden.accentColor == .systemGreen && overridden.selectionText == .alternateSelectedControlTextColor)
        // 自分で指定するときは、いま見えている色から始まる。
        let dark = try #require(NSAppearance(named: .darkAqua))
        #expect(latte.visiblePalette(in: dark) == latte.palette)
        var sepia = AppearanceConfiguration()
        sepia.theme = .sepia
        #expect(sepia.visiblePalette(in: dark)[.background].text == "#262019")

        let cell = OutlineCell()
        cell.appearanceConfiguration = latte
        cell.show(.day(LocalDate(year: 2026, month: 1, day: 1)), model: model, drafts: [:], working: [])
        func color() -> NSColor? { cell.label.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor }
        #expect(color() == latte.secondaryText)
        cell.backgroundStyle = .emphasized
        #expect(color() == latte.selectionText.withAlphaComponent(0.8))
    }

    @Test func errorsAppearInTheWindowInUse() {
        model.isSettingsActive = true
        model.deleteType("missing")
        model.errorMessage = "失敗"
        #expect(model.showsErrorInSettings)
        model.errorMessage = nil
        model.isSettingsActive = false
        model.errorMessage = "失敗"
        #expect(!model.showsErrorInSettings)
    }

    @Test func asksWhichWorkspacesToStart() async throws {
        let app = TaskWorkspace(repository: "example.com/me/app", branch: "login", worktree: "/nowhere"), web = TaskWorkspace(repository: "example.com/me/web")
        let item = try store.add(title: "作業", workspaces: [app, web]), child = try store.add(title: "子", to: .parent(item.id))
        let plain = try store.add(title: "調べる")
        await model.start()
        model.requestStart(item)
        var request = try #require(model.startRequest)
        #expect(!request.usesFolder && request.rows.map(\.repository) == ["example.com/me/app", "example.com/me/web"])
        #expect(request.rows.map(\.isBranchFixed) == [true, false] && request.rows.allSatisfy { $0.isChecked && $0.worktree == nil })
        model.requestStart(item, only: "example.com/me/web")
        #expect(model.startRequest?.rows.map(\.isChecked) == [false, true])
        // サブタスクは、親のリポジトリを初めに入れ、ブランチは引き継がない。
        model.requestStart(child)
        request = try #require(model.startRequest)
        #expect(request.rows.map(\.repository) == ["example.com/me/app", "example.com/me/web"] && request.rows.allSatisfy { $0.branch.isEmpty && !$0.isBranchFixed })
        model.requestStart(plain)
        #expect(model.startRequest?.rows.isEmpty == true && model.places(of: plain).isEmpty)
    }

    @Test func sharesChangesWithTheOtherMac() async throws {
        await model.start()
        let paths = store.paths
        let other = ToddPaths(dataRoot: paths.dataRoot, localRoot: scratch.root.appending(path: "other"))
        let timeline = try TimelineStore(paths: other), sync = try StateSync(paths: other, host: "other", name: "別のMac")
        let item = FetchedItem(externalId: "a", occurredAt: Date(), title: "件名", summary: "", author: nil, url: nil)
        try timeline.save(FetchResult(items: [item], cursor: nil, hasMore: false), "sample")
        try sync.run()
        // フォルダの変化に気付いて取り込み、画面にも出す。
        #expect(await eventually { model.timeline.entries.count == 1 && model.sync.replicas.contains { $0.name == "別のMac" } })

        // ここでの操作は、落ち着いてから書き出す。
        model.timeline.toggleFavorite(try #require(model.timeline.entries.first))
        #expect(await eventually { (try? sync.importReplicas()) != nil && (try? timeline.entries().first?.isFavorite) == true })
        // 終了する直前の操作も、書き出してから終える。
        try model.timeline.store.setFavorite(try #require(model.timeline.entries.first).id, false)
        await model.prepareToQuit()
        try sync.importReplicas()
        #expect(try timeline.entries().first?.isFavorite == false)
        #expect(model.sync.error == nil)
    }
}
