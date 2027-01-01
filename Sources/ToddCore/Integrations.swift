import Foundation

/// このMacへの登録。`todd` コマンド、AIのスキルとhook、Gitの除外の設定、Herdr.appのmodを、オーナーが設定画面で足し引きする。
///
/// どれもオーナーの設定ファイルなので、TODDの分だけを書き換える。ファイルがリンクなら、リンクを残して実体を書く。
public struct Integrations: Sendable {
    public enum Item: String, CaseIterable, Identifiable, Sendable {
        case command, claudeSkills, codexSkills, claude, codex, ignore, herdr
        public var id: String { rawValue }
    }

    public enum State: Equatable, Sendable {
        case registered
        case missing
        /// 以前の版の登録か、別の場所のTODDを指す登録が残っているか、一部しか登録されていない
        case outdated(String)
        /// オーナーのものがあるか、ファイルを読めないため、書き換えない
        case blocked(String)
    }

    /// 作業場に置く目印の名前
    public static let markerName = WorkMarker.name

    private let environment: [String: String]
    /// アプリに同梱した `todd`
    private let cli: String
    /// アプリに同梱したスキルのフォルダ
    private let skills: String?
    private let home: String
    private let herdr: HerdrMods

    /// アプリに同梱したHerdrのmod。アプリの外でビルドしたものを直接動かしたときは `nil`。
    public static var bundledHerdrMods: URL? { PluginCatalog.bundledResource("herdr") }

    public init(
        environment: [String: String], cli: String, skills: String? = AssistantGuide.bundledSkills?.path, herdrMods: URL? = bundledHerdrMods
    ) {
        herdr = HerdrMods(environment: environment, resources: herdrMods)
        self.skills = skills
        self.environment = environment
        self.cli = cli
        home = environment["HOME"] ?? NSHomeDirectory()
    }

    // MARK: 場所

    public func file(of item: Item) -> String {
        switch item {
        case .command: "\(home)/.local/bin/todd"
        case .claudeSkills: "\(claudeFolder)/skills"
        case .codexSkills: "\(home)/.agents/skills"
        case .claude: "\(claudeFolder)/settings.json"
        case .codex: "\(folder("CODEX_HOME") ?? "\(home)/.codex")/hooks.json"
        case .ignore: ignoreFile
        case .herdr: "\(herdr.home)/mods"
        }
    }

    private var claudeFolder: String { folder("CLAUDE_CONFIG_DIR") ?? "\(home)/.claude" }

    private func folder(_ variable: String) -> String? { environment[variable].flatMap { $0.isEmpty ? nil : $0 } }

    private var ignoreFile: String {
        if let path = Git(folder: home, environment: environment).ask("config", "--global", "--path", "core.excludesFile") { return path }
        return "\(folder("XDG_CONFIG_HOME") ?? "\(home)/.config")/git/ignore"
    }

    // MARK: 操作

    public func state(of item: Item) -> State {
        do {
            return switch item {
            case .command: commandState()
            case .claudeSkills, .codexSkills: skillsState(item)
            case .claude: try hookState(.claude)
            case .codex: try hookState(.codex)
            case .ignore: try ignoreLines().contains(WorkMarker.name) ? .registered : .missing
            case .herdr: herdr.state()
            }
        } catch {
            return .blocked((error as? ToddError)?.message ?? error.localizedDescription)
        }
    }

    public func register(_ item: Item) throws {
        switch item {
        case .command: try registerCommand()
        case .claudeSkills, .codexSkills: try registerSkills(item)
        case .claude: try editHooks(.claude) { Self.add(to: &$0, .claude) }
        case .codex: try editHooks(.codex) { Self.add(to: &$0, .codex) }
        case .ignore:
            let old = try read(ignoreFile) ?? ""
            guard try !ignoreLines().contains(WorkMarker.name) else { return }
            try write(old + (old.isEmpty || old.hasSuffix("\n") ? "" : "\n") + WorkMarker.name + "\n", to: ignoreFile)
        case .herdr: try herdr.register()
        }
    }

    public func unregister(_ item: Item) throws {
        switch item {
        case .command:
            switch commandState() {
            case .registered, .outdated: try FileManager.default.removeItem(atPath: file(of: .command))
            case .missing: break
            case .blocked(let reason): throw ToddError(.failed, reason)
            }
        case .claudeSkills, .codexSkills: try unregisterSkills(item)
        case .claude: try editHooks(.claude, Self.removeAll)
        case .codex: try editHooks(.codex, Self.removeAll)
        case .ignore:
            guard let old = try read(ignoreFile), try ignoreLines().contains(WorkMarker.name) else { return }
            try write(old.components(separatedBy: "\n").filter { $0 != WorkMarker.name }.joined(separator: "\n"), to: ignoreFile)
        case .herdr: try herdr.unregister()
        }
    }

    // MARK: コマンド

    private func commandState() -> State {
        let path = file(of: .command)
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        guard info.st_mode & S_IFMT == S_IFLNK, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
            return .blocked("同じ名前の別のファイルがあります")
        }
        if target == cli { return .registered }
        guard target.hasSuffix("/TODD.app/Contents/Helpers/todd") else { return .blocked("別のものへのリンクがあります: \(target)") }
        return .outdated("別の場所のTODDを指しています: \(LocalPath.abbreviate(target))")
    }

    private func registerCommand() throws {
        let path = file(of: .command), manager = FileManager.default
        guard manager.isExecutableFile(atPath: cli) else { throw ToddError(.notFound, "アプリの中に todd が見つかりません: \(cli)") }
        switch commandState() {
        case .registered: return
        case .blocked(let reason): throw ToddError(.failed, "\(LocalPath.abbreviate(path)) を作れません。\(reason)")
        case .outdated: try manager.removeItem(atPath: path)
        case .missing: try manager.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(atPath: path, withDestinationPath: cli)
    }

    // MARK: スキル

    private enum SkillLink: Equatable {
        case registered, missing
        /// 別の場所のTODDを指すリンクか、もう一方のAIの登録が消えて切れたリンク
        case outdated(String)
        case blocked(String)
    }

    private func skillLink(_ name: String, in item: Item) -> SkillLink {
        let path = "\(file(of: item))/\(name)"
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        guard info.st_mode & S_IFMT == S_IFLNK else { return .blocked("同じ名前の別のスキルがあります: \(name)") }
        let places = Self.follow(path)
        // dotfilesの設定などで、もう一方のAIのリンクを経由していても、同梱のスキルに着けば登録済みとみなす。
        if let skills, let bundled = LocalPath.canonical("\(skills)/\(name)"), LocalPath.canonical(path) == bundled { return .registered }
        if let place = places.first(where: { $0.hasSuffix("/TODD.app/Contents/Resources/skills/\(name)") }) {
            return .outdated("別の場所のTODDを指しています: \(LocalPath.abbreviate(place))")
        }
        if let last = places.last, last == "\(file(of: Self.otherSkills(item)))/\(name)", lstat(last, &info) != 0 {
            return .outdated("リンクの先がありません: \(LocalPath.abbreviate(last))")
        }
        return .blocked("同じ名前の別のスキルへのリンクがあります: \(name)")
    }

    private static func otherSkills(_ item: Item) -> Item { item == .claudeSkills ? .codexSkills : .claudeSkills }

    /// リンクを1つずつたどった場所。先がなくても、書かれている場所までを返す。
    private static func follow(_ path: String) -> [String] {
        var places: [String] = [], current = path
        while places.count < 16, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current) {
            current = target.hasPrefix("/") ? target : "\((current as NSString).deletingLastPathComponent)/\(target)"
            current = (current as NSString).standardizingPath
            places.append(current)
        }
        return places
    }

    private func skillsState(_ item: Item) -> State {
        let links = AssistantGuide.skillNames.map { skillLink($0, in: item) }
        for case .blocked(let reason) in links { return .blocked(reason) }
        for case .outdated(let reason) in links { return .outdated(reason) }
        if links.allSatisfy({ $0 == .registered }) { return .registered }
        return links.allSatisfy { $0 == .missing } ? .missing : .outdated("一部のスキルだけが登録されています")
    }

    /// 1つでもオーナーのものと重なれば、どれも登録しない。
    private func registerSkills(_ item: Item) throws {
        let manager = FileManager.default, folder = file(of: item)
        guard let skills, AssistantGuide.skillNames.allSatisfy({ manager.fileExists(atPath: "\(skills)/\($0)/SKILL.md") }) else {
            throw ToddError(.notFound, "アプリの中にスキルが見つかりません")
        }
        if case .blocked(let reason) = skillsState(item) {
            throw ToddError(.failed, "\(LocalPath.abbreviate(folder)) に登録できません。\(reason)")
        }
        try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for name in AssistantGuide.skillNames {
            let path = "\(folder)/\(name)"
            switch skillLink(name, in: item) {
            case .registered: continue
            case .blocked(let reason): throw ToddError(.failed, reason)
            case .outdated: try manager.removeItem(atPath: path)
            case .missing: break
            }
            try manager.createSymbolicLink(atPath: path, withDestinationPath: "\(skills)/\(name)")
        }
    }

    /// TODDのリンクだけを消す。もう一方のAIがこのリンクを経由していたら、切れないように、同梱のスキルを直接指すように直す。
    private func unregisterSkills(_ item: Item) throws {
        let manager = FileManager.default, other = Self.otherSkills(item)
        for name in AssistantGuide.skillNames {
            let path = "\(file(of: item))/\(name)", dependent = "\(file(of: other))/\(name)"
            switch skillLink(name, in: item) {
            case .missing, .blocked: continue
            case .registered, .outdated: break
            }
            let isUsed = skillLink(name, in: other) == .registered && Self.follow(dependent).contains(path)
            try manager.removeItem(atPath: path)
            if isUsed, let skills {
                try manager.removeItem(atPath: dependent)
                try manager.createSymbolicLink(atPath: dependent, withDestinationPath: "\(skills)/\(name)")
            }
        }
    }

    // MARK: hook

    /// 使うイベント。許可の待ちが終わったことは、ツールが動き終えたときに分かる。
    static func events(_ agent: ChatAgent) -> [String] {
        ["SessionStart", "UserPromptSubmit", "PermissionRequest", "PostToolUse", "Interrupt", "Stop"]
            + (agent == .claude ? ["StopFailure"] : []) + ["SessionEnd"]
    }

    /// 設定ファイルはMacの間で共有されることがあるので、ホームの場所を書き込まず、`todd` のないMacでは何もしない。
    static func command(_ agent: ChatAgent) -> String {
        #"[ ! -x "$HOME/.local/bin/todd" ] || "$HOME/.local/bin/todd" hook --agent \#(agent.rawValue)"#
    }

    private static func isOwn(_ handler: OrderedJSON) -> Bool {
        handler["command"]?.text.map { $0.contains("/.local/bin/todd\"") && $0.contains(" hook") } ?? false
    }

    private static func group(_ agent: ChatAgent) -> OrderedJSON {
        func member(_ key: String, _ value: OrderedJSON) -> OrderedJSON.Member { .init(key: key, rawKey: "\"\(key)\"", value: value) }
        return .object([member("hooks", .array([.object([
            member("type", .string("command")), member("command", .string(command(agent))), member("timeout", .scalar("30")),
        ])]))])
    }

    private static func handlers(_ groups: OrderedJSON?) -> [OrderedJSON] { groups?.elements?.flatMap { $0["hooks"]?.elements ?? [] } ?? [] }

    private func hookState(_ agent: ChatAgent) throws -> State {
        let hooks = try hookSettings(agent)["hooks"]
        let own = (hooks?.members ?? []).flatMap { member in Self.handlers(member.value).filter(Self.isOwn).map { (member.key, $0) } }
        if own.isEmpty { return .missing }
        let events = Self.events(agent)
        let isCurrent = own.count == events.count && Set(own.map(\.0)) == Set(events) && own.allSatisfy { $0.1["command"]?.text == Self.command(agent) }
        return isCurrent ? .registered : .outdated("以前の版の登録です")
    }

    private func hookSettings(_ agent: ChatAgent) throws -> OrderedJSON {
        let path = file(of: agent == .claude ? .claude : .codex)
        guard let text = try read(path), !text.allSatisfy(\.isWhitespace) else { return .object([]) }
        let unreadable = ToddError(.failed, "\(LocalPath.abbreviate(path)) を読み取れないため、書き換えません")
        guard let settings = try? OrderedJSON(Data(text.utf8)), settings.members != nil else { throw unreadable }
        // 知らない形なら、壊さないように触れない。
        if let hooks = settings["hooks"] {
            guard let members = hooks.members, members.allSatisfy({ $0.value.elements?.allSatisfy { $0["hooks"]?.elements != nil } == true }) else { throw unreadable }
        }
        return settings
    }

    private func editHooks(_ agent: ChatAgent, _ change: (inout OrderedJSON) -> Void) throws {
        let old = try hookSettings(agent)
        var settings = old
        change(&settings)
        if settings != old { try write(settings.formatted() + "\n", to: file(of: agent == .claude ? .claude : .codex)) }
    }

    /// Codexは、ファイルの中の位置で信頼を覚える。ほかのhookの位置を変えないように、あるものはその場で直し、新しいものは末尾に足す。
    private static func add(to settings: inout OrderedJSON, _ agent: ChatAgent) {
        let events = events(agent)
        for event in (settings["hooks"]?.members ?? []).map(\.key) where !events.contains(event) { remove(event, from: &settings) }
        var hooks = settings["hooks"] ?? .object([])
        for event in events {
            var groups = hooks[event]?.elements ?? [], isPlaced = false
            for (index, element) in groups.enumerated() where element["hooks"]?.elements?.contains(where: isOwn) == true {
                let others = element["hooks"]?.elements?.filter { !isOwn($0) } ?? []
                guard others.isEmpty, !isPlaced else { continue }
                groups[index] = group(agent)
                isPlaced = true
            }
            if !isPlaced { groups.append(group(agent)) }
            hooks[event] = .array(groups)
        }
        settings["hooks"] = hooks
    }

    private static func removeAll(_ settings: inout OrderedJSON) {
        for event in (settings["hooks"]?.members ?? []).map(\.key) { remove(event, from: &settings) }
    }

    /// TODDのhookを外し、それで空になった入れ物も消す。
    private static func remove(_ event: String, from settings: inout OrderedJSON) {
        guard var hooks = settings["hooks"], let groups = hooks[event]?.elements, handlers(hooks[event]).contains(where: isOwn) else { return }
        let rest: [OrderedJSON] = groups.compactMap { group in
            guard let handlers = group["hooks"]?.elements, handlers.contains(where: isOwn) else { return group }
            let others = handlers.filter { !isOwn($0) }
            var group = group
            group["hooks"] = .array(others)
            return others.isEmpty ? nil : group
        }
        hooks[event] = rest.isEmpty ? nil : .array(rest)
        settings["hooks"] = hooks.members?.isEmpty == true ? nil : hooks
    }

    // MARK: ファイル

    private func ignoreLines() throws -> [String] { try read(ignoreFile)?.components(separatedBy: "\n") ?? [] }

    private func read(_ path: String) throws -> String? { try Files.readText(URL(filePath: path)) }

    /// 実体と同じフォルダで書き終えてから、置き換える。
    private func write(_ text: String, to path: String) throws {
        let manager = FileManager.default
        var info = stat(), target = path
        if lstat(path, &info) == 0 {
            guard let resolved = LocalPath.canonical(path) else { throw ToddError(.failed, "リンクの先が見つかりません: \(LocalPath.abbreviate(path))") }
            target = resolved
        }
        let permissions = try? manager.attributesOfItem(atPath: target)[.posixPermissions]
        let folder = URL(filePath: target).deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let draft = folder.appending(path: ".todd-\(UUIDv7.generate())")
        defer { try? manager.removeItem(at: draft) }
        try Data(text.utf8).write(to: draft)
        if let permissions { try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: draft.path) }
        guard rename(draft.path, target) == 0 else {
            throw ToddError(.failed, "\(LocalPath.abbreviate(path)) に書き込めません: \(String(cString: strerror(errno)))")
        }
    }
}
