import Foundation
import GRDB

/// タスクに登録したPRの、最後に調べた状態。
public struct PullRequest: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public enum State: String, Codable, Sendable, DatabaseValueConvertible { case open, merged, closed }

    public static let databaseTableName = "pull_requests"

    public let url: String
    public let state: State
    public let isDraft: Bool
    /// マージしたか、閉じた日時
    public let endedAt: Date?
    public var checkedAt: Date

    /// 調べた時刻のほかに、変わったところがあるか
    func differs(from other: PullRequest?) -> Bool {
        guard var other else { return true }
        other.checkedAt = checkedAt
        return self != other
    }
}

/// `gh` でPRの状態を調べる。GitHubプラグインを有効にしていなくても使う。
public struct PullRequests: Sendable {
    private let environment: [String: String]
    private let hosts: Set<String>

    /// URLは同期フォルダにあり、別の端末やAIからも書き換えられる。`gh` が知らないサーバーに認証情報を送らないように、
    /// 接続先は、github.comと、GitHubプラグインで選んだものに限る。
    public init(configuration: Configuration, environment: [String: String]) {
        let chosen = configuration.plugins["github"]?.settings["host"]?.lowercased()
        hosts = Set(["github.com", chosen].compactMap(\.self))
        // 接続先の設定も同期フォルダにある。次の2つは、ghがgithub.com以外のどのサーバーにも送るので、渡さない。
        // `gh auth login` で登録した認証情報は、登録したサーバーにだけ送られる。
        self.environment = environment.filter { !["GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"].contains($0.key) }
    }

    /// 登録したIssueとPRから、PRだけを選ぶ。
    public static func urls(of item: TaskItem) -> [String] {
        item.github.compactMap(GitHubLink.normalized).filter { $0.contains("/pull/") }
    }

    public func fetch(_ url: String) throws -> PullRequest {
        guard GitHubLink.normalized(url) == url, let host = URL(string: url)?.host()?.lowercased() else {
            throw ToddError(.invalidInput, "PRのURLではありません: \(url)")
        }
        guard hosts.contains(host) else { throw ToddError(.failed, "\(host) は、GitHubプラグインの接続先に選ばれていません") }
        guard let executable = AgentEnvironment.locate("gh", in: environment) else { throw ToddError(.failed, "gh コマンドが見つかりません") }
        let result = try Command.run(
            executable, ["pr", "view", url, "--json", "state,isDraft,mergedAt,closedAt"],
            environment: environment.merging(["GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "NO_COLOR": "1"]) { $1 }, timeout: 20
        )
        guard result.status == 0 else {
            let message = TimelineStore.singleLine(String(decoding: result.error.suffix(500), as: UTF8.self), limit: 300)
            throw ToddError(.failed, message.isEmpty ? "ghが失敗しました" : message)
        }
        return try Self.parse(result.output, url: url, at: Date())
    }

    static func parse(_ data: Data, url: String, at date: Date) throws -> PullRequest {
        struct Response: Decodable { let state: String, isDraft: Bool, mergedAt: Date?, closedAt: Date? }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let response = try? decoder.decode(Response.self, from: data), let state = PullRequest.State(rawValue: response.state.lowercased()) else {
            throw ToddError(.failed, "ghの応答を読み取れません")
        }
        return PullRequest(
            url: url, state: state, isDraft: response.isDraft, endedAt: state == .open ? nil : response.mergedAt ?? response.closedAt ?? date, checkedAt: date
        )
    }
}

extension ChatStore {
    /// URLごとの、最後に調べた状態
    public func pullRequests() throws -> [String: PullRequest] {
        try read { Dictionary(uniqueKeysWithValues: try PullRequest.fetchAll($0).map { ($0.url, $0) }) }
    }

    /// 調べた時刻だけが変わったときは、ほかのプロセスに知らせない。
    func save(_ pull: PullRequest) throws {
        let changed = try read { try PullRequest.fetchOne($0, key: pull.url) }
        try quietly { try pull.save($0) }
        if pull.differs(from: changed) { ChangeNotification.post() }
    }

    // MARK: AIに送った知らせ

    func sentEvents(to tab: String) throws -> Set<String> {
        try read { try String.fetchSet($0, sql: "SELECT event FROM agent_messages WHERE tab = ?", arguments: [tab]) }
    }

    /// 送る前に記録する。途中で止まっても、同じ出来事を2度送らない。
    func recordSending(_ events: [String], to tab: String) throws {
        try quietly { db in
            for event in events { try db.execute(sql: "INSERT OR IGNORE INTO agent_messages (tab, event) VALUES (?, ?)", arguments: [tab, event]) }
        }
    }

    /// 送れなかったので、次の機会に送り直せるようにする。
    func cancelSending(_ events: [String], to tab: String) throws {
        try quietly { db in
            for event in events { try db.execute(sql: "DELETE FROM agent_messages WHERE tab = ? AND event = ?", arguments: [tab, event]) }
        }
    }
}
