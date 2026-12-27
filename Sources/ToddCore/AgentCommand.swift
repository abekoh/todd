import Foundation

/// チャットのAIを起動するコマンド。
public struct AgentCommand: Equatable, Sendable {
    public let arguments: [String]

    /// hookを同期フォルダに置くと、そこへ書き込める別の端末から、実行するコマンドを差し替えられてしまう。
    /// そのため、起動するたびに引数で渡す。引数なら、AIがさらに起動したAIにも引き継がれない。
    public init(_ tab: ChatTab, cli: String, paths: ToddPaths) {
        let hook = "\(Self.quoted(cli)) hook"
        let resumed = tab.hasConversation ? tab.session.flatMap { Self.isSession($0) ? $0 : nil } : nil
        switch tab.agent {
        case .claude:
            // 同期フォルダの .claude/settings.json には、起動時に実行するコマンドを書ける。
            // 別の端末から書き込まれても動かないように、オーナー自身の設定だけを読ませる。
            // 同時に読まれなくなる指示とスキルは、このMacのフォルダから渡す。
            var arguments = [
                "--settings", Self.claudeSettings(hook: hook, kind: tab.kind), "--setting-sources", "user",
                "--plugin-dir", paths.claudePlugin.path, "--append-system-prompt", AssistantGuide.instructions,
            ]
            if let resumed {
                arguments += ["--resume", resumed]
            } else {
                if let session = tab.session { arguments += ["--session-id", session] }
                if let prompt = Self.prompt(tab) { arguments.append(prompt) }
            }
            self.arguments = arguments
        case .codex:
            // toddコマンドは索引とロックをこのMacのフォルダに書く。
            // 上位のフォルダにある .codex を読ませないように、作業フォルダをプロジェクトの最上位とみなさせる。
            var options = ["--add-dir", paths.localRoot.path, "-c", "project_root_markers=[]"]
            for event in ["SessionStart", "UserPromptSubmit", "PermissionRequest", "Stop"] {
                options += ["-c", "hooks.\(event)=[{hooks=[{type=\"command\",command=\(Self.toml(hook))}]}]"]
            }
            if let resumed {
                arguments = ["resume"] + options + [resumed]
            } else {
                arguments = options + (Self.prompt(tab).map { [$0] } ?? [])
            }
        }
    }

    /// 会話IDはhookの入力から受け取る。`-` で始まる値などがAIのオプションとして解釈されないように、使える文字を限る。
    static func isSession(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,127}/) != nil
    }

    /// 起動直後にAIへ渡す依頼文。
    static func prompt(_ tab: ChatTab) -> String? {
        guard let task = tab.task else { return nil }
        let request = tab.request.map { "\n\nオーナーの依頼:\n\($0)" } ?? ""
        return switch tab.kind {
        case .draft: "todd-draft スキルに従って、タスク \(task) の内容を書いてください。\(request)"
        case .grill: "todd-grill スキルに従って、タスク \(task) のGrillを始めてください。\(tab.agent == .claude ? "質問には必ずAskUserQuestionツールを使ってください。" : "")\(request)"
        case .resident, .manual: nil
        }
    }

    private static func claudeSettings(hook: String, kind: ChatTab.Kind) -> String {
        struct Settings: Encodable {
            // hookはTODDへの通知なので、AIがコマンドとして実行することは許さない。
            // 設定の変更と、外部のサービスからの取得の開始は、オーナーに確認する。
            struct Permissions: Encodable {
                let allow: [String]
                let ask = ["Bash(todd workspace start:*)", "Bash(todd workspace clean:*)", "Bash(todd config set:*)", "Bash(todd plugin enable:*)", "Bash(todd plugin set:*)"], deny = ["Bash(todd hook:*)"]
            }
            struct Matcher: Encodable { let hooks: [Hook] }
            struct Hook: Encodable { let type = "command", command: String }
            let permissions: Permissions
            let hooks: [String: [Matcher]]
        }
        let events = ["SessionStart", "UserPromptSubmit", "PermissionRequest", "Notification", "Stop", "StopFailure"]
        let matcher = Settings.Matcher(hooks: [.init(command: hook)])
        // 作成はオーナーが見ていない裏のタブで進み、第三者の書いた項目も読むので、内容を書くためのコマンドに限る。
        let allow = kind == .draft
            ? ["current", "task list", "task show", "task section", "task edit", "type list", "timeline show", "draft finish"]
                .map { "Bash(todd \($0):*)" }
            : ["Bash(todd:*)"]
        let settings = Settings(permissions: .init(allow: allow), hooks: Dictionary(uniqueKeysWithValues: events.map { ($0, [matcher]) }))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try! encoder.encode(settings), as: UTF8.self)
    }

    /// シェルの1語にする。
    private static func quoted(_ word: String) -> String { "'" + word.replacing("'", with: "'\\''") + "'" }

    /// TOMLの文字列にする。
    private static func toml(_ text: String) -> String {
        "\"" + text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
    }
}

/// 外部コマンドに渡す環境変数。
public enum AgentEnvironment {
    /// アプリで1度だけ読み込んだ環境変数。チャットとプラグインで共有する。
    public static let shared = Task { await load() }

    /// Finderから起動したアプリにはシェルの設定が渡らないので、ログインシェルに尋ねる。
    /// 答えが得られなければ、アプリの環境変数をそのまま使う。
    public static func load(timeout: TimeInterval = 10) async -> [String: String] {
        // 先に取り除くので、シェルの設定ファイルで決めたCLAUDE_CODE_などの値は残る。
        let current = withoutHost(ProcessInfo.processInfo.environment)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: forTerminal(ask(current, timeout) ?? current))
            }
        }
    }

    private static func ask(_ current: [String: String], _ timeout: TimeInterval) -> [String: String]? {
        let marker = "TODD-ENVIRONMENT-\(UUIDv7.generate())"
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: current["SHELL"] ?? "/bin/zsh")
        // シェルの設定が何かを表示しても読み分けられるように、目印の後だけを使う。
        process.arguments = ["-l", "-i", "-c", "printf '%s\\0' \(marker); /usr/bin/env -0"]
        process.environment = current
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        // 設定の中で止まるシェルを、待ち続けない。
        let limit = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: limit)
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        limit.cancel()
        return parse(data, after: marker)
    }

    static func parse(_ data: Data, after marker: String) -> [String: String]? {
        guard let start = data.range(of: Data((marker + "\0").utf8)) else { return nil }
        var result: [String: String] = [:]
        for entry in data[start.upperBound...].split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard let separator = text.firstIndex(of: "=") else { continue }
            result[String(text[..<separator])] = String(text[text.index(after: separator)...])
        }
        return result.isEmpty ? nil : result
    }

    /// 起動元の端末やAIに固有の値を取り除く。
    static func withoutHost(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            key != "CLAUDECODE" && !["CLAUDE_CODE_", "TERM", "TODD_"].contains { key.hasPrefix($0) }
        }
    }

    static func forTerminal(_ environment: [String: String]) -> [String: String] {
        var result = environment.filter { !["PWD", "OLDPWD", "SHLVL", "_"].contains($0.key) }
        result["TERM"] = "xterm-256color"
        result["COLORTERM"] = "truecolor"
        if result["LANG"] == nil, result["LC_ALL"] == nil { result["LANG"] = "ja_JP.UTF-8" }
        return result
    }

    /// タブで動くAIの環境変数。同梱の `todd` を、保存先を固定して使えるようにする。
    public static func environment(
        for tab: ChatTab, base: [String: String], cli: String, paths: ToddPaths
    ) -> [String: String] {
        var result = base
        result["PATH"] = [(cli as NSString).deletingLastPathComponent, base["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        result["TODD_TAB_ID"] = tab.id
        result["TODD_TASK_ID"] = tab.task
        result["TODD_DATA_DIR"] = paths.dataRoot.path
        result["TODD_LOCAL_DIR"] = paths.localRoot.path
        return result
    }

    public static func locate(_ command: String, in environment: [String: String]) -> String? {
        (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/\(command)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
