import Foundation
import Testing
@testable import ToddCore

@Suite struct IntegrationTests {
    let home = URL.temporaryDirectory.appending(path: "todd-home-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let integrations: Integrations
    var cli: String { home.appending(path: "Applications/TODD.app/Contents/Helpers/todd").path }

    init() throws {
        let cli = home.appending(path: "Applications/TODD.app/Contents/Helpers/todd")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\ncat; echo \"$@\"\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        integrations = Integrations(environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"], cli: cli.path, skills: cli.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources/skills").path)
        for name in AssistantGuide.skillNames { try write(name, "\(bundle)/\(name)/SKILL.md") }
    }

    private let bundle = "Applications/TODD.app/Contents/Resources/skills"
    private func isOutdated(_ item: Integrations.Item) -> Bool { if case .outdated = integrations.state(of: item) { true } else { false } }
    private func target(_ name: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path(name)) }

    private func path(_ name: String) -> String { home.appending(path: name).path }
    private func text(_ name: String) throws -> String { try String(contentsOfFile: path(name), encoding: .utf8) }
    private func write(_ text: String, _ name: String) throws {
        let url = home.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    /// dotfilesで管理しているファイルのように、別の場所へのリンクにする。
    private func link(_ name: String, to target: String) throws {
        try FileManager.default.createDirectory(at: home.appending(path: name).deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: path(name), withDestinationPath: path(target))
    }
    private func isLink(_ name: String) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: path(name))) != nil }

    @Test func linksTheCommandWithoutReplacingOtherFiles() throws {
        #expect(integrations.state(of: .command) == .missing)
        try integrations.register(.command)
        #expect(integrations.state(of: .command) == .registered)
        try integrations.unregister(.command)
        #expect(integrations.state(of: .command) == .missing)

        // worktreeでビルドしたTODDを指すリンクは、消えていても付け替える。
        try FileManager.default.createSymbolicLink(atPath: path(".local/bin/todd"), withDestinationPath: "/gone/.build/TODD.app/Contents/Helpers/todd")
        guard case .outdated = integrations.state(of: .command) else { Issue.record("別のTODDへのリンクを見分けられない"); return }
        try integrations.register(.command)
        #expect(integrations.state(of: .command) == .registered)

        for other in ["file", "link"] {
            try FileManager.default.removeItem(atPath: path(".local/bin/todd"))
            if other == "file" { try write("mine", ".local/bin/todd") } else { try link(".local/bin/todd", to: "mine") }
            guard case .blocked = integrations.state(of: .command) else { Issue.record("オーナーのものを見分けられない"); return }
            #expect(throws: ToddError.self) { try integrations.register(.command) }
            #expect(throws: ToddError.self) { try integrations.unregister(.command) }
        }
    }

    @Test(arguments: [Integrations.Item.claudeSkills, .codexSkills]) func linksAllSkillsAtOnce(_ item: Integrations.Item) throws {
        let folder = item == .claudeSkills ? ".claude/skills" : ".agents/skills"
        #expect(integrations.state(of: item) == .missing)
        try write("mine", "\(folder)/mine/SKILL.md")
        try integrations.register(item)
        try integrations.register(item)
        #expect(integrations.state(of: item) == .registered)
        for name in AssistantGuide.skillNames {
            #expect(target("\(folder)/\(name)") == path("\(bundle)/\(name)"))
            #expect(try text("\(folder)/\(name)/SKILL.md") == name)
        }
        // 足りないものと、消えた別のTODDを指すものは、登録し直せる。
        try FileManager.default.removeItem(atPath: path("\(folder)/todd"))
        #expect(isOutdated(item))
        try FileManager.default.createSymbolicLink(atPath: path("\(folder)/todd"), withDestinationPath: "/gone/.build/TODD.app/Contents/Resources/skills/todd")
        #expect(isOutdated(item))
        try integrations.register(item)
        #expect(integrations.state(of: item) == .registered)
        try integrations.unregister(item)
        #expect(integrations.state(of: item) == .missing && target("\(folder)/todd") == nil)
        #expect(try text("\(folder)/mine/SKILL.md") == "mine" && text("\(bundle)/todd/SKILL.md") == "todd")

        // オーナーの同名のスキルがあれば、どれも登録しない。
        try write("mine", "other/SKILL.md")
        for isLink in [false, true] {
            if isLink { try link("\(folder)/todd-draft", to: "other") } else { try write("mine", "\(folder)/todd-draft/SKILL.md") }
            guard case .blocked(let reason) = integrations.state(of: item) else { Issue.record("オーナーのスキルを見分けられない"); return }
            #expect(reason.contains("todd-draft"))
            #expect(throws: ToddError.self) { try integrations.register(item) }
            try integrations.unregister(item)
            #expect(try text("\(folder)/todd-draft/SKILL.md") == "mine" && target("\(folder)/todd") == nil)
            try FileManager.default.removeItem(atPath: path("\(folder)/todd-draft"))
        }
    }

    /// dotfilesの設定が、~/.claude/skills のリンクを ~/.agents/skills に張り直していることがある。
    @Test func followsSkillLinksThroughTheOtherFolder() throws {
        try integrations.register(.claudeSkills)
        for name in AssistantGuide.skillNames { try link(".agents/skills/\(name)", to: ".claude/skills/\(name)") }
        #expect(integrations.state(of: .codexSkills) == .registered)
        // Codexの登録は残し、切れないように直接のリンクにする。
        try integrations.unregister(.claudeSkills)
        #expect(integrations.state(of: .claudeSkills) == .missing && integrations.state(of: .codexSkills) == .registered)
        #expect(target(".agents/skills/todd") == path("\(bundle)/todd"))
        try integrations.unregister(.codexSkills)
        #expect(integrations.state(of: .codexSkills) == .missing)

        // ほかの手段で先のリンクが消えても、切れたリンクを外せる。
        for name in AssistantGuide.skillNames { try link(".agents/skills/\(name)", to: ".claude/skills/\(name)") }
        #expect(isOutdated(.codexSkills))
        try integrations.unregister(.codexSkills)
        #expect(target(".agents/skills/todd") == nil && integrations.state(of: .codexSkills) == .missing)
    }

    @Test func followsTheClaudeConfigFolder() {
        let moved = Integrations(environment: ["HOME": home.path, "CLAUDE_CONFIG_DIR": path("config")], cli: cli, skills: nil)
        #expect(moved.file(of: .claudeSkills) == path("config/skills") && moved.file(of: .codexSkills) == path(".agents/skills"))
        #expect(throws: ToddError.self) { try moved.register(.claudeSkills) }
    }

    @Test(arguments: [Integrations.Item.claude, .codex]) func addsOnlyItsOwnHooks(_ item: Integrations.Item) throws {
        let file = item == .claude ? ".claude/settings.json" : ".codex/hooks.json"
        let original = """
            {
              "z": 1.50,
              "hooks": {
                "Stop": [
                  {
                    "hooks": [
                      {
                        "command": "/usr/local/bin/other \\u3042 a/b",
                        "type": "command"
                      }
                    ]
                  }
                ]
              },
              "a": [],
              "b": {}
            }

            """
        try write(original, "dotfiles/settings.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path("dotfiles/settings.json"))
        try link(file, to: "dotfiles/settings.json")
        #expect(integrations.state(of: item) == .missing)
        try integrations.register(item)
        #expect(integrations.state(of: item) == .registered && isLink(file))
        let registered = try text(file)
        // ほかの行は、順序も書き方も変えない。
        #expect(registered.contains("  \"z\": 1.50,\n  \"hooks\": {\n    \"Stop\": [\n") && registered.contains("other \\u3042 a/b"))
        let hooks = try #require((try JSONSerialization.jsonObject(with: Data(registered.utf8)) as? [String: Any])?["hooks"] as? [String: [[String: Any]]])
        #expect(hooks["Stop"]?.count == 2 && hooks["SessionStart"]?.count == 1 && (hooks["StopFailure"] != nil) == (item == .claude))
        #expect(((hooks["Stop"]?[0]["hooks"] as? [[String: Any]])?[0]["command"] as? String)?.hasPrefix("/usr/local/bin/other") == true)
        #expect(try FileManager.default.attributesOfItem(atPath: path("dotfiles/settings.json"))[.posixPermissions] as? Int == 0o600)
        try integrations.register(item)
        #expect(try text(file) == registered)

        // 以前の版の登録は、置き場所を変えずに直す。
        try write(registered.replacing("hook --agent", with: "hook --old"), "dotfiles/settings.json")
        guard case .outdated = integrations.state(of: item) else { Issue.record("以前の版の登録を見分けられない"); return }
        try integrations.register(item)
        #expect(try text(file) == registered)

        try integrations.unregister(item)
        #expect(try text(file) == original && isLink(file))
    }

    @Test func leavesUnreadableSettingsAlone() throws {
        for broken in ["{ // コメント\n}", "[]", #"{"hooks": []}"#, #"{"hooks": {"Stop": [{"command": "x"}]}}"#, "{"] {
            try write(broken, ".claude/settings.json")
            guard case .blocked = integrations.state(of: .claude) else { Issue.record("読めない設定を見分けられない: \(broken)"); continue }
            #expect(throws: ToddError.self) { try integrations.register(.claude) }
            #expect(throws: ToddError.self) { try integrations.unregister(.claude) }
            #expect(try text(".claude/settings.json") == broken)
        }
        // ファイルがなければ作り、解除すると空に戻る。
        try integrations.register(.codex)
        #expect(integrations.state(of: .codex) == .registered)
        try integrations.unregister(.codex)
        #expect(try text(".codex/hooks.json") == "{}\n")
        // 先のないリンクを、ファイルに置き換えない。
        try link(".config/git/ignore", to: "nowhere/ignore")
        #expect(throws: ToddError.self) { try integrations.register(.ignore) }
        #expect(isLink(".config/git/ignore"))
    }

    @Test func ignoresTheMarkerInEveryRepository() throws {
        try write(".DS_Store", "dotfiles/ignore")
        try link(".config/git/ignore", to: "dotfiles/ignore")
        try integrations.register(.ignore)
        try integrations.register(.ignore)
        #expect(try text("dotfiles/ignore") == ".DS_Store\n.todd\n" && isLink(".config/git/ignore"))
        #expect(integrations.state(of: .ignore) == .registered)
        try integrations.unregister(.ignore)
        #expect(try text("dotfiles/ignore") == ".DS_Store\n")

        try write("[core]\n\texcludesFile = ~/mine\n", ".gitconfig")
        try integrations.register(.ignore)
        #expect(try text("mine") == ".todd\n" && text("dotfiles/ignore") == ".DS_Store\n")
    }

    /// `todd` がないMacでは、登録したhookが何もせずに成功する。
    @Test func hookCommandWorksOnlyWhereToddExists() throws {
        func run() throws -> (Int32, String) {
            let result = try Command.run(
                "/bin/sh", ["-c", Integrations.command(.claude)], environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"], input: Data("in ".utf8), timeout: 5
            )
            return (result.status, String(decoding: result.output, as: UTF8.self))
        }
        #expect(try run() == (0, ""))
        try integrations.register(.command)
        #expect(try run() == (0, "in hook --agent claude\n"))
    }
}
