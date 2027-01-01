import Foundation
import Testing
@testable import ToddCore

/// Herdr.appの代わりに、呼び出しを記録するだけの `herdr-app` を使う。
@Suite struct HerdrModsTests {
    let root = URL.temporaryDirectory.appending(path: "todd-herdr-test-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let integrations: Integrations
    private static let resources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Resources/herdr").standardizedFileURL

    init() throws {
        integrations = Integrations(
            environment: ["HOME": root.path, "HERDR_APP_HOME": root.appending(path: "app").path, "PATH": "\(root.path)/bin:/usr/bin:/bin"],
            cli: "/none", skills: nil, herdrMods: Self.resources
        )
        struct Patch: Decodable { let find: String }
        let patches = try JSONDecoder().decode([Patch].self, from: Data(contentsOf: Self.resources.appending(path: "side/patches.json")))
        try write(patches.map(\.find).joined(separator: "// ---\n"), "mods/sheet-side/spaces.js")
        try write("openOverlay({ mod: \"sheet-side\" }); svg(\"mods/sheet-side/a.svg\"); svg(\"mods/workspace-chrome/b.svg\")", "mods/sheet-side/main.js")
        try write("declare", "mods/sheet-side/gpui-kit.d.ts")
        try write(#"""
            {"id": "root", "type": "row", "children": [
              {"id": "side", "type": "block", "content": {"mod": "sheet-side", "props": {"part": "spaces"}}},
              {"id": "main", "type": "block", "content": {"tab": "active"}, "floating": [{"id": "mine", "content": {"mod": "mine"}}]}
            ]}
            """#, "layouts/main.json")
        try write(#"{"id": "root", "type": "block", "content": {"tab": "active"}}"#, "layouts/plain.json")
        try write("main", "current")
        let tool = root.appending(path: "bin/herdr-app")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"""
            #!/bin/sh
            cd "$HERDR_APP_HOME" || exit 1
            echo "$*" >> calls
            case "$1 $2" in
            "check "*) [ ! -e refuse ] || { echo 'broken mod' >&2; exit 1; } ;;
            "--version ") echo "herdr-app 1.2.3" ;;
            "status ") [ -e current ] || exit 2
                printf '{"layout":"%s","errors":[%s]}' "$(cat current)" "$(cat errors 2>/dev/null)" ;;
            "do layout.clone") cp layouts/main.json layouts/todd.json; printf todd > current ;;
            "do layout.switch") printf '%s' "$3" | sed 's/.*"name":"\([^"]*\)".*/\1/' | tr -d '\n' > current ;;
            *) exit 9 ;;
            esac
            """#.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }

    private func url(_ name: String) -> URL { root.appending(path: "app/\(name)") }
    private func text(_ name: String) throws -> String { try String(contentsOf: url(name), encoding: .utf8) }
    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
    private func write(_ text: String, _ name: String) throws {
        try FileManager.default.createDirectory(at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url(name), atomically: true, encoding: .utf8)
    }
    private var state: Integrations.State { integrations.state(of: .herdr) }
    private var isOutdated: Bool { if case .outdated = state { true } else { false } }
    private var isBlocked: Bool { if case .blocked = state { true } else { false } }
    /// 登録で変わりうるファイル
    private func files() throws -> [String: String] {
        var result: [String: String] = [:]
        for folder in ["mods", "layouts"] {
            for name in try FileManager.default.subpathsOfDirectory(atPath: url(folder).path) {
                result["\(folder)/\(name)"] = (try? text("\(folder)/\(name)")) ?? ""
            }
        }
        return result
    }

    @Test func registersCopiesAndRestoresTheLayout() throws {
        let original = try files()
        #expect(state == .missing)
        try integrations.register(.herdr)
        #expect(state == .registered)
        #expect(try text("current") == "todd" && text("calls").contains("do layout.clone"))
        // 標準のものは変えない。
        #expect(try files().filter { original[$0.key] != nil } == original)

        let spaces = try text("mods/todd-side/spaces.js"), main = try text("mods/todd-side/main.js")
        #expect(spaces.contains("new Marks(cx)") && spaces.contains("this.marks.mark(w, task, t)"))
        #expect(main == "openOverlay({ mod: \"todd-side\" }); svg(\"mods/todd-side/a.svg\"); svg(\"mods/workspace-chrome/b.svg\")")
        #expect(exists("mods/todd-side/todd.js") && exists("mods/todd-side/marks.js") && exists("mods/todd-side/check.svg") && exists("mods/todd-card/main.js") && exists("mods/todd-card/todd.svg"))
        #expect(!exists("mods/todd-side/patches.json") && !exists("mods/todd-side/gpui-kit.d.ts"))

        let layout = try OrderedJSON(Data(text("layouts/todd.json").utf8)), children = try #require(layout["children"]?.elements)
        #expect(children[0]["content"]?["mod"]?.text == "todd-side" && children[0]["content"]?["props"]?["part"]?.text == "spaces")
        #expect(children[1]["floating"]?.elements?.compactMap { $0["id"]?.text } == ["mine", "todd-card"])
        #expect(layout["cloned_from"]?["name"]?.text == "main" && layout["cloned_from"]?["version"]?.text == "1.2.3")

        try integrations.unregister(.herdr)
        #expect(state == .missing)
        #expect(try files() == original && text("current") == "main")
        try integrations.unregister(.herdr)
    }

    @Test func changesNothingWhenItCannotRegister() throws {
        let original = try files(), spaces = try text("mods/sheet-side/spaces.js")
        func refuses(_ reason: String) throws {
            let before = try files()
            let error = #expect(throws: ToddError.self) { try integrations.register(.herdr) }
            #expect(error?.message.contains(reason) == true, "\(error?.message ?? "")")
            #expect(try files() == before)
        }
        // 差分の目印がなくなるか、2つに増えた。
        for broken in [spaces.replacing("  row({ w, i, g, tree }", with: "  line({ w, i, g, tree }"), spaces + spaces] {
            try write(broken, "mods/sheet-side/spaces.js")
            try refuses("差分を当てられません")
        }
        try write(spaces, "mods/sheet-side/spaces.js")
        try write("", "refuse")
        try refuses("broken mod")
        try FileManager.default.removeItem(at: url("refuse"))
        // 読み込んでから失敗が分かったときは、元に戻す。
        try write(#""mod todd-card: x is not defined""#, "errors")
        try refuses("x is not defined")
        #expect(try text("current") == "main")
        // ほかのmodの失敗は、登録を妨げない。
        try write(#""mod mine: x is not defined""#, "errors")
        try integrations.register(.herdr)
        try integrations.unregister(.herdr)
        #expect(try files() == original)

        try write("plain", "current")
        try refuses("標準のサイドバーを使っていない")
        try FileManager.default.removeItem(at: url("current"))
        try refuses("動いていません")
    }

    @Test func keepsThePreviousRegistrationWhenUpdatingFails() throws {
        try integrations.register(.herdr)
        let registered = try files()
        try write(#""mod todd-side: broken""#, "errors")
        #expect(throws: ToddError.self) { try integrations.register(.herdr) }
        #expect(try files() == registered && text("current") == "todd")
    }

    @Test func noticesUpdatesOfHerdr() throws {
        try integrations.register(.herdr)
        for name in ["mods/sheet-side/main.js", "layouts/main.json"] {
            try write(try text(name) + "\n", name)
            #expect(isOutdated)
            try integrations.register(.herdr)
            #expect(state == .registered)
        }
        // 差分が当たらなくなっても、いまの登録は残し、解除もできる。
        try write("changed", "mods/sheet-side/spaces.js")
        guard case .outdated(let reason) = state else { Issue.record("差分が当たらないことを見分けられない"); return }
        #expect(reason.contains("差分を当てられません"))
        #expect(throws: ToddError.self) { try integrations.register(.herdr) }
        #expect(exists("mods/todd-side/marks.js"))
        // 一部が消えていても、古い登録として扱う。
        try FileManager.default.removeItem(at: url("mods/todd-card"))
        #expect(isOutdated)
        // Herdr.appが動いていなくても解除できる。
        try FileManager.default.removeItem(at: url("current"))
        try integrations.unregister(.herdr)
        #expect(state == .missing && !exists("layouts/todd.json"))
    }

    @Test func leavesTheOwnersFilesAlone() throws {
        for name in ["mods/todd-side/main.js", "mods/todd-card/main.js", "layouts/todd.json"] {
            try write("{}", name)
            let before = try files()
            #expect(isBlocked)
            #expect(throws: ToddError.self) { try integrations.register(.herdr) }
            #expect(throws: ToddError.self) { try integrations.unregister(.herdr) }
            #expect(try files() == before)
            try FileManager.default.removeItem(at: name.hasPrefix("mods") ? url(name).deletingLastPathComponent() : url(name))
        }
        // オーナーが手を入れたレイアウトは、名前を変えて残す。
        try integrations.register(.herdr)
        let edited = try text("layouts/todd.json") + "\n"
        try write(edited, "layouts/todd.json")
        #expect(state == .registered)
        try integrations.unregister(.herdr)
        let kept = try #require(try files().first { $0.key.hasPrefix("layouts/todd.json.old-") })
        #expect(kept.value == edited && !exists("layouts/todd.json"))

        let missing = Integrations(environment: ["HOME": root.path], cli: "/none", skills: nil, herdrMods: Self.resources)
        guard case .blocked = missing.state(of: .herdr) else { Issue.record("Herdr.appがないことを見分けられない"); return }
    }
}
