import Foundation
import GRDB

public enum ChatAgent: String, Codable, CaseIterable, Sendable, DatabaseValueConvertible {
    case claude, codex

    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }
}

/// チャットのタブ。端末そのものではなく、再開と終わりの判定に必要な記録を表す。
public struct ChatTab: Codable, Equatable, Identifiable, Sendable, FetchableRecord, PersistableRecord, AgentProgress {
    public enum Kind: String, Codable, Sendable, DatabaseValueConvertible {
        case resident, draft, grill, manual, work
        /// プラグインのボタンから始めたチャット
        case plugin
    }

    /// Grillの段階。作業する場所が未登録なら、先に軽いAIで特定し、端末と会話を新しくしてから質問を始める。
    public enum Stage: String, Codable, Sendable, DatabaseValueConvertible {
        case locating, interviewing
    }

    public static let databaseTableName = "chat_tabs"

    public let id: String
    public let kind: Kind
    public var agent: ChatAgent
    /// 使うモデル。`nil` なら `AgentCommand` の既定に従う。
    public var model: String?
    /// 考える量。`nil` なら `AgentCommand` の既定に従う。
    public var effort: String?
    /// 対象のタスク。作成、Grill、作業のタブにある。
    public let task: String?
    /// 作業のタブが受け持つリポジトリ。リポジトリを使わない作業と、ほかのタブでは `nil`。
    public let repository: String?
    /// オーナーが作成画面に書いた依頼か、プラグインが返した依頼文。やり直すときにも使う。
    public let request: String?
    /// チャットを始めたプラグインのID
    public var plugin: String?
    /// Grillのタブで、初めて起動するときに決まる。
    public var stage: Stage?
    /// 起動したフォルダ。保存先を変えたときに、別の保存先のタブを開かないようにする。
    let folder: String
    /// AIの会話ID
    public var session: String?
    /// 今回の起動で、AIが入力を受け付けるようになったか。フォルダを信頼するかなどの確認中は、まだ `false` である。
    public var hasStarted = false
    /// 会話に発言があり、再開できるか
    public var hasConversation = false
    /// AIが用件の終わりを宣言したか
    public var isFinished = false
    /// 終わりを宣言しないまま、作成が止まったか
    public var hasFailed = false
    /// 作業のAIが、タスクの完了を宣言したか。AIがまた動き出したら取り消す。
    var hasDeclared = false
    /// 許可を待っているか
    public var needsPermission = false
    /// 応答の途中か
    var isWorking = false
    /// 最後の応答がどう終わったか。応答の途中なら `nil`。
    var outcome: AgentOutcome?
    /// AIが動き出した回数
    var resumes = 0
    /// 作業のタブで、最後に判定した待ち状態。これと違う結果が出たときだけ、タスクを書き換える。
    var verdict: WaitingState?
    /// CLIからの依頼。アプリが処理したら消す。
    public var wantsFocus = false
    /// 閉じてよいか。アプリが端末を止めてから記録を消す。
    public var wantsClose = false
    /// 端末を止めて、起動し直してよいか。場所の特定が終われば次の段階へ進め、読む場所が増えたら会話を続ける。
    public var wantsRestart = false
    /// Grill中に足した参考リポジトリの名前
    public var addedRepositories: [String]?
    /// 足したうち、読めるようにする再開がまだのもの
    public var unreadRepositories: [String]?
    /// 起動したときに、AIが読めるように渡した場所
    var readablePaths: [String]?

    public var isLocating: Bool { kind == .grill && stage == .locating }
    /// まだ続くGrillか。特定の終わりは、Grillの終わりではない。
    public var isOngoingGrill: Bool { kind == .grill && !wantsClose && (!isFinished || isLocating) }

    /// このタブで動くAI自身から届いた出来事か。
    ///
    /// 登録したhookは、AIがさらに起動したAIからも届き、環境変数もそのまま引き継がれる。
    func isOwn(_ event: ChatEvent) -> Bool {
        guard hasStarted, let session, let other = event.session, other != session else { return true }
        // `/clear` などで、同じAIのまま会話が変わることはある。
        return event.name == "SessionStart" && ["clear", "resume", "fork"].contains(event.source)
    }

    /// 足した参考リポジトリを読ませるために、起動し直す必要があるか
    var needsReload: Bool { unreadRepositories?.isEmpty == false }

    /// 宣言どおりに終わったので、閉じるか、次の段階へ進める。
    mutating func complete() { if isLocating { wantsRestart = true } else { wantsClose = true } }
}

/// AIのhookから届いた出来事。
public struct ChatEvent: Decodable, Sendable {
    let name: String
    let session: String?
    let source: String?
    let notification: String?
    let cwd: String?
    let hasBackgroundWork: Bool
    /// Stop hookの差し戻しで続いた応答か
    let isContinued: Bool

    private enum Key: String, CodingKey {
        case name = "hook_event_name", session = "session_id", source, notification = "notification_type"
        case background = "background_tasks", cwd, continued = "stop_hook_active"
    }

    private struct Ignored: Decodable {}

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        name = try container.decode(String.self, forKey: .name)
        session = try container.decodeIfPresent(String.self, forKey: .session)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        notification = try container.decodeIfPresent(String.self, forKey: .notification)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        isContinued = try container.decodeIfPresent(Bool.self, forKey: .continued) ?? false
        hasBackgroundWork = try container.decodeIfPresent([Ignored].self, forKey: .background)?.isEmpty == false
    }
}

/// チャットのタブの記録。GUIとCLIの両方が読み書きする。
public final class ChatStore: Sendable {
    private let queue: DatabaseQueue
    private let folder: String
    private let lock: URL

    public init(paths: ToddPaths) throws {
        folder = paths.dataRoot.path
        lock = paths.locks.appending(path: "app.lock")
        queue = try StateDatabase.open(paths.state)
    }

    // MARK: 読み取り

    public func tabs() throws -> [ChatTab] {
        try queue.read { db in
            // 常駐タブを左端に置き、ほかは作った順に並べる。
            try ChatTab.filter(Column("folder") == folder)
                .order(sql: "kind <> 'resident', rowid").fetchAll(db)
        }
    }

    public func tab(_ id: String) throws -> ChatTab? {
        try queue.read { try ChatTab.fetchOne($0, key: id) }
    }

    /// 末尾4文字以上でも指定できる。
    public func resolve(_ reference: String) throws -> ChatTab {
        let matches = try tabs().filter { $0.id == reference || (reference.count >= 4 && $0.id.hasSuffix(reference)) }
        guard let tab = matches.first else { throw ToddError(.notFound, "タブが見つかりません: \(reference)") }
        guard matches.count == 1 else { throw ToddError(.invalidInput, "複数のタブに一致します: \(reference)") }
        return tab
    }

    // MARK: 開始と終了

    /// 常駐タブがなければ作る。
    public func ensureResident(agent: ChatAgent) throws {
        try write { db in
            let exists = try ChatTab.filter(Column("folder") == folder && Column("kind") == ChatTab.Kind.resident).fetchCount(db) > 0
            if !exists { try insert(.resident, agent: agent, task: nil, request: nil, focus: false, db) }
        }
    }

    @discardableResult
    public func open(agent: ChatAgent) throws -> ChatTab {
        try write { try insert(.manual, agent: agent, task: nil, request: nil, focus: true, $0) }
    }

    /// Grillを始める。同じタスクのGrillが開いていれば、それを前面に出す。
    @discardableResult
    public func startGrill(_ task: String, agent: ChatAgent, model: String? = nil, effort: String? = nil, request: String? = nil) throws -> ChatTab {
        try AgentCommand.validate(agent, model: model, effort: effort)
        return try write { db in
            if var tab = try find(.grill, task, db), tab.isOngoingGrill {
                tab.wantsFocus = true
                try tab.update(db)
                return tab
            }
            return try insert(.grill, agent: agent, model: model, effort: effort, task: task, request: request, focus: true, db)
        }
    }

    /// AIに内容を書かせる。失敗した作成があれば、同じ依頼でやり直す。モデルとeffortも、AIが同じなら引き継ぐ。
    @discardableResult
    public func startDraft(_ task: String, agent: ChatAgent, model: String? = nil, effort: String? = nil, request: String? = nil) throws -> ChatTab {
        try AgentCommand.validate(agent, model: model, effort: effort)
        return try write { db in
            var (request, model, effort) = (request, model, effort)
            if var old = try find(.draft, task, db) {
                guard old.hasFailed || old.isFinished else {
                    throw ToddError(.failed, "このタスクは、すでにAIが作成しています")
                }
                request = request ?? old.request
                if old.agent == agent { (model, effort) = (model ?? old.model, effort ?? old.effort) }
                old.wantsClose = true
                try old.update(db)
            }
            return try insert(.draft, agent: agent, model: model, effort: effort, task: task, request: request, focus: false, db)
        }
    }

    /// プラグインが返した依頼文で、タスクのチャットを始める。ボタンを押すたびに、新しいタブを作る。
    @discardableResult
    public func startPluginChat(_ task: String, plugin: String, request: String, agent: ChatAgent) throws -> ChatTab {
        try write { try insert(.plugin, agent: agent, task: task, request: request, plugin: plugin, focus: true, $0) }
    }

    /// タスクの作業を始める。AIは作業場ごとに1つとし、すでにあれば、それを前面に出す。
    @discardableResult
    public func startWork(_ task: String, repository: String? = nil, agent: ChatAgent, model: String? = nil, effort: String? = nil, focus: Bool = true) throws -> ChatTab {
        try AgentCommand.validate(agent, model: model, effort: effort)
        return try write { db in
            if var tab = try find(.work, task, repository: repository, db) {
                tab.wantsFocus = tab.wantsFocus || focus
                // 次に起動するときから使う。別のAI向けのモデル名は渡さない。
                if tab.agent == agent { (tab.model, tab.effort) = (model ?? tab.model, effort ?? tab.effort) }
                try tab.update(db)
                return tab
            }
            return try insert(.work, agent: agent, model: model, effort: effort, task: task, repository: repository, request: nil, focus: focus, db)
        }
    }

    func record(_ verdict: WaitingState?, for id: String) throws { try change(id) { $0.verdict = verdict } }
    func record(_ stage: ChatTab.Stage, for id: String) throws { try change(id) { $0.stage = stage } }

    /// 場所の特定を終えたタブで、Grillを新しい会話として始められるようにする。
    func beginInterview(_ id: String) throws {
        try change(id) { tab in
            Self.clearConversation(&tab)
            tab.stage = .interviewing
        }
    }

    /// 起動し直す前に呼ぶ。会話と段階は残す。
    func reload(_ id: String) throws {
        try change(id) { tab in
            (tab.hasStarted, tab.isWorking, tab.needsPermission, tab.wantsRestart) = (false, false, false, false)
        }
    }

    /// 起動するときに、AIが読めるように渡した場所を記録する。
    func record(readable paths: [String], for id: String) throws { try change(id) { $0.readablePaths = paths } }

    /// 質問中のGrillに、参考リポジトリを足す。読めるようにする再開が必要なものの名前を返す。
    ///
    /// Codexは、場所を伝えればそのまま読めるので、再開しない。
    public func addReferences(_ repositories: [(name: String, path: String)], tab id: String?, task: String) throws -> Set<String> {
        guard let id else { throw ToddError(.failed, "参考リポジトリを足せるのは、TODDのGrillのAIだけです") }
        return try write { db in
            guard var tab = try ChatTab.fetchOne(db, key: id), tab.kind == .grill, tab.task == task,
                  tab.stage == .interviewing, !tab.isFinished, !tab.wantsClose else {
                throw ToddError(.invalidInput, "このタブは、このタスクの質問中のGrillではありません: \(task)")
            }
            var added = tab.addedRepositories ?? [], unread = tab.unreadRepositories ?? [], needed: Set<String> = []
            for (name, path) in repositories {
                if !added.contains(name) { added.append(name) }
                guard tab.agent == .claude, tab.readablePaths?.contains(path) != true else { continue }
                if !unread.contains(name) { unread.append(name) }
                needed.insert(name)
            }
            tab.addedRepositories = added
            tab.unreadRepositories = unread.isEmpty ? nil : unread
            try tab.update(db)
            return needed
        }
    }

    /// 用件の終わりを宣言する。タブは、いまの応答が終わってから閉じる。作業のタブは、オーナーが完了にするまで残す。
    public func finish(_ kind: ChatTab.Kind, tab id: String?, task: String) throws {
        guard let id else {
            throw ToddError(.failed, "終わりを宣言できるのは、TODDのチャットで動くAIだけです")
        }
        try write { db in
            guard var tab = try ChatTab.fetchOne(db, key: id), tab.kind == kind, tab.task == task else {
                throw ToddError(.invalidInput, "このタブの対象ではないタスクです: \(task)")
            }
            // `isFinished` にすると、応答の終わりにタブが閉じる。
            if kind == .work { tab.hasDeclared = true } else { tab.isFinished = true }
            tab.hasFailed = false
            try tab.update(db)
        }
    }

    // MARK: 状態の変化

    /// AIのhookを受けて、タブの状態を変える。
    public func handle(_ event: ChatEvent, tab id: String) throws {
        try change(id) { tab in
            // hookが届くのは、起動時の確認が済んだあとである。
            tab.hasStarted = true
            let wasWorking = tab.isWorking
            tab.follow(event)
            // 応答の途中の許可待ちから戻っただけなら、取り消さない。宣言のコマンドそのものに許可が要ることもある。
            if tab.kind == .work, event.name == "UserPromptSubmit" || (!wasWorking && tab.isWorking) || (event.name == "SessionStart" && event.source == "clear") {
                tab.hasDeclared = false
            }
            switch event.name {
            case "SessionStart":
                // `/clear` などで会話が変わったら、次の起動では新しい方を再開する。
                if let session = event.session, AgentCommand.isSession(session) { tab.session = session }
                // 再開できたので、足した場所は読める。信頼の確認で終了したら届かず、次の再開でもう一度伝える。
                if event.source == "resume" { tab.unreadRepositories = nil }
            case "UserPromptSubmit":
                tab.hasFailed = false
            case "Stop":
                if tab.isFinished {
                    tab.complete()
                } else if tab.kind == .draft, !event.hasBackgroundWork {
                    tab.hasFailed = true
                } else if tab.needsReload, !event.hasBackgroundWork {
                    tab.wantsRestart = true
                }
            case "StopFailure":
                if tab.isFinished { tab.complete() } else if tab.kind == .draft { tab.hasFailed = true }
            default:
                break
            }
        }
    }

    /// AIのプロセスが終わったときに呼ぶ。
    public func processEnded(_ id: String) throws {
        try change(id) { tab in
            tab.hasStarted = false
            tab.isWorking = false
            tab.needsPermission = false
            if tab.isFinished { tab.complete() } else if tab.kind == .draft { tab.hasFailed = true }
        }
    }

    /// アプリが動いていない間にAIが止まったタブを、起動時に整理する。
    public func recover(live: Set<String> = []) throws {
        for tab in try tabs() where !live.contains(tab.id) { try processEnded(tab.id) }
    }

    /// 会話を最初からやり直す。`options` がなければ、同じAIのときだけモデルとeffortを引き継ぐ。
    public func reset(_ id: String, agent: ChatAgent, options: (model: String?, effort: String?)? = nil) throws {
        try change(id) { tab in
            if let options {
                (tab.model, tab.effort) = options
            } else if tab.agent != agent {
                (tab.model, tab.effort) = (nil, nil)
            }
            tab.agent = agent
            Self.clearConversation(&tab)
            // 場所が未登録のままなら、特定からやり直す。
            tab.stage = nil
        }
    }

    private static func clearConversation(_ tab: inout ChatTab) {
        tab.session = initialSession(tab.agent)
        (tab.hasStarted, tab.hasConversation, tab.isFinished, tab.hasFailed) = (false, false, false, false)
        (tab.isWorking, tab.needsPermission, tab.wantsRestart, tab.outcome) = (false, false, false, nil)
        tab.hasDeclared = false
        // 足した参考リポジトリは残し、新しい会話には最初から読ませる。
        (tab.unreadRepositories, tab.readablePaths) = (nil, nil)
    }

    public func permissionAnswered(_ id: String) throws { try change(id) { $0.needsPermission = false } }
    public func requestFocus(_ id: String) throws { try change(id) { $0.wantsFocus = true } }
    public func clearFocusRequest(_ id: String) throws { try change(id) { $0.wantsFocus = false } }

    public func requestClose(_ id: String) throws {
        try change(id) { tab in
            guard tab.kind != .resident else { throw ToddError(.invalidInput, "常駐タブは閉じられません") }
            tab.wantsClose = true
        }
    }

    /// 端末を止めたあとに、記録を消す。
    public func remove(_ id: String) throws {
        try write { db in
            _ = try ChatTab.deleteOne(db, key: id)
            try db.execute(sql: "DELETE FROM agent_messages WHERE tab = ?", arguments: [id])
        }
    }

    // MARK: オーナーが開いたAI

    public func sessions() throws -> [AgentSession] {
        try queue.read { try AgentSession.filter(Column("folder") == folder).order(sql: "rowid").fetchAll($0) }
    }

    func session(_ id: String) throws -> AgentSession? { try queue.read { try AgentSession.fetchOne($0, key: id) } }

    /// 記録がなければ、渡されたものから始める。
    func follow(_ event: ChatEvent, _ initial: AgentSession) throws {
        try write { db in
            let old = try AgentSession.fetchOne(db, key: initial.id)
            var session = old ?? initial
            (session.process, session.processStartedAt) = (initial.process, initial.processStartedAt)
            session.follow(event)
            session.isEnded = event.name == "SessionEnd"
            if session != old { try session.save(db) }
        }
    }

    func record(_ verdict: WaitingState?, forSession id: String) throws {
        try write { db in
            guard var session = try AgentSession.fetchOne(db, key: id), session.verdict != verdict else { return }
            session.verdict = verdict
            try session.update(db)
        }
    }

    func removeSessions(_ ids: [String]) throws { try write { _ = try AgentSession.deleteAll($0, keys: ids) } }

    // MARK: 進み具合の記入

    func report(of workspace: String) throws -> String? {
        try queue.read { try String.fetchOne($0, sql: "SELECT fingerprint FROM work_reports WHERE workspace = ?", arguments: [workspace]) }
    }

    /// 画面には出ないので、変更は知らせない。
    func setReport(_ fingerprint: String, of workspace: String) throws {
        try queue.write { try $0.execute(sql: "INSERT OR REPLACE INTO work_reports (workspace, fingerprint) VALUES (?, ?)", arguments: [workspace, fingerprint]) }
    }

    // MARK: アプリの起動

    /// チャットを動かすアプリであることを示す。戻り値を持っている間だけ有効で、すでに別のアプリが動いていれば `nil` を返す。
    public func claimApp() throws -> AppClaim? { try AppClaim(lock) }

    /// チャットを動かすアプリが起動しているか
    public func isAppRunning() throws -> Bool { try AppClaim(lock) == nil }

    // MARK: 内部の処理

    func read<Value>(_ body: (Database) throws -> Value) throws -> Value { try queue.read(body) }
    /// 画面に出ない変更なので、知らせない。
    func quietly(_ body: (Database) throws -> Void) throws { try queue.write(body) }

    private func write<Result>(_ body: (Database) throws -> Result) throws -> Result {
        let (result, changed) = try queue.writeWithoutTransaction { db in
            let before = db.totalChangesCount
            var result: Result?
            // 読んでから書くまでの間に、ほかのプロセスの書き込みが入らないようにする。
            try db.inTransaction(.immediate) {
                result = try body(db)
                return .commit
            }
            return (result!, db.totalChangesCount != before)
        }
        if changed { ChangeNotification.post() }
        return result
    }

    private func change(_ id: String, _ body: (inout ChatTab) throws -> Void) throws {
        try write { db in
            guard var tab = try ChatTab.fetchOne(db, key: id) else { return }
            let before = tab
            try body(&tab)
            if tab != before { try tab.update(db) }
        }
    }

    private func find(_ kind: ChatTab.Kind, _ task: String, repository: String? = nil, _ db: Database) throws -> ChatTab? {
        try ChatTab.filter(Column("folder") == folder && Column("kind") == kind && Column("task") == task && !Column("wantsClose"))
            .filter(Column("repository") == repository)
            .fetchOne(db)
    }

    @discardableResult
    private func insert(
        _ kind: ChatTab.Kind, agent: ChatAgent, model: String? = nil, effort: String? = nil, task: String?, repository: String? = nil, request: String?,
        plugin: String? = nil, focus: Bool, _ db: Database
    ) throws -> ChatTab {
        let request = request?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tab = ChatTab(
            id: UUIDv7.generate(), kind: kind, agent: agent, model: model, effort: effort, task: task, repository: repository,
            request: request?.isEmpty == false ? request : nil, plugin: plugin,
            folder: folder, session: Self.initialSession(agent), wantsFocus: focus
        )
        try tab.insert(db)
        return tab
    }

    /// Claude CodeのIDは起動時に指定する。Codexでは指定できないので、hookから受け取る。
    private static func initialSession(_ agent: ChatAgent) -> String? {
        agent == .claude ? UUIDv7.generate() : nil
    }
}

/// アプリが動いている間だけ持つロック。異常終了したときはOSが解放する。
public final class AppClaim: Sendable {
    private let descriptor: Int32

    init?(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 子プロセスのAIに引き継がれると、アプリの終了後もロックが残る。
        descriptor = Darwin.open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw ToddError(.failed, "ロックファイルを開けません: \(String(cString: strerror(errno)))")
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            close(descriptor)
            return nil
        }
    }

    deinit {
        // ほかのスレッドが起動している途中の子プロセスにも、一瞬だけ引き継がれる。閉じるだけでは、その間ロックが残る。
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

/// Markdownから作り直せない記録を入れるDB(`state.sqlite`)。
enum StateDatabase {
    static func open(_ file: URL) throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = GRDB.Configuration()
        configuration.busyMode = .timeout(10)
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        try queue.writeWithoutTransaction { _ = try String.fetchOne($0, sql: "PRAGMA journal_mode = WAL") }
        try migrator.migrate(queue)
        return queue
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        PluginRecords.register(&migrator)
        migrator.registerMigration("chat_tabs") { db in
            try db.create(table: "chat_tabs") { table in
                table.primaryKey("id", .text)
                table.column("kind", .text).notNull()
                table.column("agent", .text).notNull()
                table.column("task", .text)
                table.column("request", .text)
                table.column("folder", .text).notNull()
                table.column("session", .text)
                for flag in ["hasStarted", "hasConversation", "isFinished", "hasFailed", "needsPermission", "wantsFocus", "wantsClose"] {
                    table.column(flag, .boolean).notNull().defaults(to: false)
                }
            }
        }
        migrator.registerMigration("timeline") { db in
            try db.create(table: "timeline_items") { table in
                table.primaryKey("id", .text)
                table.column("plugin", .text).notNull()
                table.column("externalId", .text).notNull()
                table.column("occurredAt", .datetime).notNull().indexed()
                table.column("title", .text).notNull()
                table.column("summary", .text).notNull()
                table.column("author", .text)
                table.column("url", .text)
                table.column("updatedAt", .datetime).notNull()
                table.uniqueKey(["plugin", "externalId"])
            }
            // 再取得で上書きされないように、オーナーの操作は項目と分ける。
            try db.create(table: "timeline_marks") { table in
                table.primaryKey("item", .text)
                table.column("isFavorite", .boolean).notNull().defaults(to: false)
                table.column("task", .text)
                table.column("updatedAt", .datetime).notNull()
            }
            try db.create(table: "plugin_cursors") { table in
                table.primaryKey("plugin", .text)
                table.column("cursor", .text)
                table.column("attemptedAt", .datetime)
                table.column("fetchedAt", .datetime)
                table.column("failures", .integer).notNull().defaults(to: 0)
                table.column("error", .text)
            }
        }
        migrator.registerMigration("work_tabs") { db in
            try db.alter(table: "chat_tabs") { table in
                table.add(column: "model", .text)
                table.add(column: "effort", .text)
                table.add(column: "isWorking", .boolean).notNull().defaults(to: false)
                table.add(column: "verdict", .text)
            }
        }
        migrator.registerMigration("sync") { db in
            // ほかのMacの記録と、お気に入りとタスクを別々に比べるための時刻
            try db.alter(table: "timeline_marks") { table in
                table.add(column: "favoriteAt", .datetime)
                table.add(column: "taskAt", .datetime)
            }
            try db.execute(sql: "UPDATE timeline_marks SET favoriteAt = updatedAt, taskAt = CASE WHEN task IS NULL THEN NULL ELSE updatedAt END")
            try db.create(table: "sync_state") { table in
                table.primaryKey("machine", .text)
                table.column("fingerprint", .text).notNull()
                table.column("name", .text)
                table.column("exportedAt", .datetime)
                table.column("syncedAt", .datetime).notNull()
                table.column("error", .text)
            }
        }
        migrator.registerMigration("work_repositories") { db in
            try db.alter(table: "chat_tabs") { $0.add(column: "repository", .text) }
        }
        migrator.registerMigration("grill_stages") { db in
            try db.alter(table: "chat_tabs") { table in
                table.add(column: "stage", .text)
                table.add(column: "wantsRestart", .boolean).notNull().defaults(to: false)
            }
        }
        // 節目の出来事。IssueやPRをあとから登録しても、それまでの分をLogsに書けるように残す。
        migrator.registerMigration("plugin_events") { db in
            try db.create(table: "plugin_events") { table in
                table.primaryKey("id", .text)
                table.column("plugin", .text).notNull()
                table.column("subject", .text).notNull()
                table.column("label", .text).notNull()
                table.column("text", .text).notNull()
                table.column("occurredAt", .datetime).notNull()
                table.column("repository", .text)
                table.column("branch", .text)
            }
        }
        migrator.registerMigration("work_hooks") { db in
            try db.alter(table: "chat_tabs") { table in
                table.add(column: "outcome", .text)
                table.add(column: "resumes", .integer).notNull().defaults(to: 0)
            }
            try db.create(table: "agent_sessions") { table in
                table.primaryKey("id", .text)
                for name in ["folder", "task", "agent", "workspace"] { table.column(name, .text).notNull() }
                for name in ["repository", "terminal", "outcome", "verdict"] { table.column(name, .text) }
                for name in ["process", "processStartedAt"] { table.column(name, .integer) }
                for flag in ["hasConversation", "needsPermission", "isWorking", "isEnded"] { table.column(flag, .boolean).notNull() }
                table.column("resumes", .integer).notNull()
            }
            try db.create(table: "work_reports") { table in
                table.primaryKey("workspace", .text)
                table.column("fingerprint", .text).notNull()
            }
        }
        migrator.registerMigration("grill_references") { db in
            try db.alter(table: "chat_tabs") { table in
                for name in ["addedRepositories", "unreadRepositories", "readablePaths"] { table.add(column: name, .text) }
            }
        }
        migrator.registerMigration("completion") { db in
            try db.alter(table: "chat_tabs") { $0.add(column: "hasDeclared", .boolean).notNull().defaults(to: false) }
            try db.create(table: "pull_requests") { table in
                table.primaryKey("url", .text)
                table.column("state", .text).notNull()
                table.column("isDraft", .boolean).notNull()
                table.column("endedAt", .datetime)
                table.column("checkedAt", .datetime).notNull()
            }
            // 作業のAIに送った出来事。同じものを2度送らないために残す。
            try db.create(table: "agent_messages") { table in
                table.column("tab", .text).notNull()
                table.column("event", .text).notNull()
                table.primaryKey(["tab", "event"])
            }
        }
        migrator.registerMigration("plugin_chats") { db in
            try db.alter(table: "chat_tabs") { $0.add(column: "plugin", .text) }
        }
        return migrator
    }
}
