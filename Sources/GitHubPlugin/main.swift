// GitHubのIssueとPRの更新を取得するTODDのプラグイン。認証とAPIの呼び出しは `gh` に任せる。
import Foundation

struct Failure: Error { let message: String }

struct Cursor: Codable {
    /// 出来事を返す前の版の続きなら、最初から取り直して、それまでの出来事も返す。
    static let currentVersion = 2
    var version: Int?
    /// ホストか検索条件が変わったら、最初から取り直す。
    var host: String
    var query: String
    /// これ以降に更新されたものを調べる
    var after: String
    /// 取得済みのIssueとPRのURLと、そのときの更新日時
    var seen: [String: String]
    /// 取得の途中なら、次のページの位置と、最初のページを取得した時刻
    var page: String?
    var startedAt: String?
}

struct Request: Decodable {
    struct Settings: Decodable { let host: String?, query: String? }
    let method: String
    let settings: Settings
    let cursor: Cursor?
}

struct Response: Encodable {
    struct Item: Encodable {
        let externalId: String, occurredAt: String, title: String, summary: String, author: String?, url: String
    }
    /// IssueやPRの節目の出来事。TODDがタスクのログに書く。
    struct Event: Encodable {
        let id: String, subject: String, label: String, text: String, occurredAt: String, repository: String?, branch: String?
    }
    let items: [Item]
    let events: [Event]
    let cursor: Cursor
    let hasMore: Bool
}

struct Actor: Decodable { let login: String? }

/// IssueやPRに起きた出来事。種類によって、入っている項目が違う。
struct Event: Decodable {
    struct Label: Decodable { let name: String }
    struct Comments: Decodable {
        struct Comment: Decodable { let bodyText: String }
        let nodes: [Comment?]?
    }
    struct Commit: Decodable {
        struct Author: Decodable { let name: String?, user: Actor? }
        let messageHeadline: String
        let author: Author?
    }
    let __typename: String
    let actor: Actor?
    let author: Actor?
    let bodyText: String?
    let state: String?
    let comments: Comments?
    let commit: Commit?
    let label: Label?
    let assignee: Actor?
    let requestedReviewer: Actor?
    let previousTitle: String?

    var person: String? { (actor ?? author)?.login ?? commit?.author?.user?.login ?? commit?.author?.name }

    private var verdict: String {
        switch state {
        case "APPROVED": "承認"
        case "CHANGES_REQUESTED": "変更を依頼"
        default: "レビュー"
        }
    }

    /// 何が起きたかと、その内容
    var description: (what: String, detail: String) {
        switch __typename {
        case "IssueComment": ("コメント", bodyText ?? "")
        case "PullRequestReview":
            // 行へのコメントだけのレビューでは、本文が空になる。
            (verdict, bodyText.flatMap { $0.isEmpty ? nil : $0 } ?? comments?.nodes?.compactMap(\.self).last?.bodyText ?? "")
        case "PullRequestCommit": ("コミットを追加", commit?.messageHeadline ?? "")
        case "HeadRefForcePushedEvent": ("force push", "")
        case "MergedEvent": ("マージ", "")
        case "ClosedEvent": ("クローズ", "")
        case "ReopenedEvent": ("再オープン", "")
        case "ReadyForReviewEvent": ("レビュー可能に変更", "")
        case "ConvertToDraftEvent": ("下書きに変更", "")
        case "ReviewRequestedEvent": ("\(requestedReviewer?.login ?? "チーム")にレビューを依頼", "")
        case "AssignedEvent": ("担当者に\(assignee?.login ?? "不明なアカウント")を追加", "")
        case "UnassignedEvent": ("担当者から\(assignee?.login ?? "不明なアカウント")を削除", "")
        case "LabeledEvent": ("ラベル「\(label?.name ?? "")」を追加", "")
        case "UnlabeledEvent": ("ラベル「\(label?.name ?? "")」を削除", "")
        case "RenamedTitleEvent": ("タイトルを変更", previousTitle.map { "変更前: \($0)" } ?? "")
        default: ("更新", "")
        }
    }
}

struct Subject: Decodable {
    struct Repository: Decodable { let nameWithOwner: String }
    struct Events: Decodable { let nodes: [Event?]? }
    let __typename: String
    let number: Int
    let title: String
    let url: String
    let updatedAt: String
    let bodyText: String
    let author: Actor?
    let repository: Repository
    let timelineItems: Events?
    let createdAt: String?
    let headRefName: String?
    let headRepository: Repository?
    let milestones: Milestones?
    let reviews: Milestones?

    struct Milestones: Decodable {
        struct Milestone: Decodable {
            let __typename: String, id: String, url: String?, createdAt: String?, submittedAt: String?, state: String?, actor: Actor?, author: Actor?
        }
        let nodes: [Milestone?]?
    }

    func events(host: String) -> [Response.Event] {
        let isPullRequest = __typename == "PullRequest"
        let name = repository.nameWithOwner.split(separator: "/").last.map(String.init) ?? repository.nameWithOwner
        func event(_ id: String, _ text: String, at date: String, by person: Actor?) -> Response.Event {
            Response.Event(
                id: id, subject: url, label: "\(isPullRequest ? "PR" : "Issue") \(name)#\(number)", text: text + (person?.login.map { "(\($0))" } ?? ""),
                occurredAt: date, repository: headRepository.map { "\(host)/\($0.nameWithOwner)" }, branch: headRefName
            )
        }
        let milestones = ((milestones?.nodes ?? []) + (reviews?.nodes ?? [])).compactMap(\.self)
        let merged = milestones.first { $0.__typename == "MergedEvent" }?.createdAt
        let created = createdAt.map { [event("\(url)#created", "を作成した", at: $0, by: author)] } ?? []
        return created + milestones.compactMap { milestone in
            guard let date = milestone.createdAt ?? milestone.submittedAt else { return nil }
            let text: String
            switch (milestone.__typename, milestone.state) {
            case ("MergedEvent", _): text = "をマージした"
            // マージすると、続けてクローズも記録される。
            case ("ClosedEvent", _):
                if let merged, date >= merged { return nil }
                text = "をクローズした"
            case ("ReopenedEvent", _): text = "を再オープンした"
            case ("PullRequestReview", "APPROVED"): text = "を承認した"
            case ("PullRequestReview", "CHANGES_REQUESTED"): text = "に変更を依頼した"
            default: return nil
            }
            return event(milestone.url ?? "\(url)#\(milestone.id)", text, at: date, by: milestone.actor ?? milestone.author)
        }
    }

    var item: Response.Item {
        // 自分の書きかけのレビューは、まだ起きていない出来事として扱う。
        let events = (timelineItems?.nodes ?? []).compactMap(\.self).filter { $0.state != "PENDING" }
        var latest = events.last
        // マージすると、続けてクローズも記録される。
        if latest?.__typename == "ClosedEvent", let previous = events.dropLast().last, previous.__typename == "MergedEvent" {
            latest = previous
        }
        let (what, detail) = latest?.description ?? ("作成", bodyText)
        let kind = __typename == "PullRequest" ? "PR" : "Issue"
        return Response.Item(
            externalId: url, occurredAt: updatedAt, title: title,
            summary: "\(repository.nameWithOwner)#\(number)(\(kind)) \(what)" + (detail.isEmpty ? "" : "\n\(detail)"),
            author: latest == nil ? author?.login : latest?.person, url: url
        )
    }
}

struct Output: Decodable {
    struct Values: Decodable { let search: Search? }
    struct Search: Decodable {
        struct PageInfo: Decodable { let hasNextPage: Bool, endCursor: String? }
        let pageInfo: PageInfo
        let nodes: [Subject?]?
    }
    struct Problem: Decodable { let type: String?, message: String }
    let data: Values?
    let errors: [Problem]?
}

/// 更新日時を進めない相互参照などは、最新の出来事に見えてしまうので取得しない。
let commonEvents = """
    ISSUE_COMMENT CLOSED_EVENT REOPENED_EVENT ASSIGNED_EVENT UNASSIGNED_EVENT LABELED_EVENT UNLABELED_EVENT RENAMED_TITLE_EVENT
    """
/// チームの名前は、読むのに別の権限が要るので取得しない。
let document = """
    query($search: String!, $page: String) {
      search(type: ISSUE_ADVANCED, query: $search, first: 50, after: $page) {
        pageInfo { hasNextPage endCursor }
        nodes {
          __typename
          ... on Issue {
            number title url updatedAt bodyText author { login } repository { nameWithOwner }
            timelineItems(last: 3, itemTypes: [\(commonEvents)]) { nodes { __typename ...common } }
            createdAt milestones: timelineItems(last: 20, itemTypes: [CLOSED_EVENT REOPENED_EVENT]) { nodes { __typename ...milestone } }
          }
          ... on PullRequest {
            number title url updatedAt bodyText author { login } repository { nameWithOwner }
            timelineItems(last: 3, itemTypes: [
              \(commonEvents) PULL_REQUEST_COMMIT PULL_REQUEST_REVIEW HEAD_REF_FORCE_PUSHED_EVENT MERGED_EVENT
              READY_FOR_REVIEW_EVENT CONVERT_TO_DRAFT_EVENT REVIEW_REQUESTED_EVENT
            ]) {
              nodes {
                __typename ...common
                ... on PullRequestCommit { commit { messageHeadline author { name user { login } } } }
                ... on PullRequestReview { state bodyText author { login } comments(last: 1) { nodes { bodyText } } }
                ... on HeadRefForcePushedEvent { actor { login } }
                ... on MergedEvent { actor { login } }
                ... on ReadyForReviewEvent { actor { login } }
                ... on ConvertToDraftEvent { actor { login } }
                ... on ReviewRequestedEvent { actor { login } requestedReviewer { ... on User { login } } }
              }
            }
            createdAt headRefName headRepository { nameWithOwner }
            milestones: timelineItems(last: 20, itemTypes: [CLOSED_EVENT REOPENED_EVENT MERGED_EVENT]) {
              nodes { __typename ...milestone ... on MergedEvent { id url createdAt actor { login } } }
            }
            reviews(last: 20, states: [APPROVED, CHANGES_REQUESTED]) { nodes { __typename id url state submittedAt author { login } } }
          }
        }
      }
    }
    fragment milestone on Node {
      ... on ClosedEvent { id url createdAt actor { login } }
      ... on ReopenedEvent { id createdAt actor { login } }
    }
    fragment common on Node {
      ... on IssueComment { bodyText author { login } }
      ... on ClosedEvent { actor { login } }
      ... on ReopenedEvent { actor { login } }
      ... on AssignedEvent { actor { login } assignee { ... on User { login } ... on Bot { login } } }
      ... on UnassignedEvent { actor { login } assignee { ... on User { login } ... on Bot { login } } }
      ... on LabeledEvent { actor { login } label { name } }
      ... on UnlabeledEvent { actor { login } label { name } }
      ... on RenamedTitleEvent { actor { login } previousTitle }
    }
    """

func search(_ text: String, host: String, page: String?) throws -> Output.Search {
    let process = Process(), output = Pipe(), errorOutput = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/env")
    // `-F` は `@` で始まる値をファイル名とみなすので、`-f` で渡す。
    process.arguments = ["gh", "api", "graphql", "--hostname", host, "-f", "query=\(document)", "-f", "search=\(text)"]
        + (page.map { ["-f", "page=\($0)"] } ?? [])
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errorOutput
    try process.run()
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    let errorText = String(decoding: try errorOutput.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    process.waitUntilExit()

    let result = Result { try JSONDecoder().decode(Output.self, from: data) }
    // 一部の組織だけ読めないときも `gh` は失敗で終わるが、残りの結果は入っている。
    if let search = try? result.get().data?.search { return search }
    if process.terminationStatus == 0 { throw Failure(message: "GitHubの応答を読み取れません: \(result)") }

    let problem = (try? result.get())?.errors?.first
    if process.terminationStatus == 4 || errorText.contains("HTTP 401") {
        throw Failure(message: "\(host)に認証できません。ターミナルで gh auth login --hostname \(host) を実行してください")
    }
    let message = problem?.message ?? (errorText.isEmpty ? "終了コード \(process.terminationStatus)" : errorText)
    if problem?.type?.hasPrefix("RATE_LIMIT") == true || message.lowercased().contains("rate limit") {
        throw Failure(message: "GitHubの利用上限に達しました。時間をおいて自動で取得し直します")
    }
    throw Failure(message: "ghが失敗しました: \(message)")
}

func fetch(_ request: Request) throws -> Response {
    let query = (request.settings.query ?? "").trimmingCharacters(in: .whitespaces)
    var host = (request.settings.host ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    if host.isEmpty { host = "github.com" }
    guard host.wholeMatch(of: /[a-z0-9][a-z0-9.-]*(:[0-9]+)?/) != nil else {
        throw Failure(message: "ホストは github.com のように、https:// を付けずに指定してください")
    }

    let day: TimeInterval = 24 * 3600, now = Date()
    var cursor = request.cursor.flatMap { $0.version == Cursor.currentVersion && $0.host == host && $0.query == query ? $0 : nil }
        ?? Cursor(version: Cursor.currentVersion, host: host, query: query, after: "", seen: [:])
    // TODDは30日で項目を消すので、それより古い更新は調べない。日時はすべて同じ形のUTCなので、文字列のまま比べられる。
    if cursor.page == nil {
        cursor.after = max(cursor.after, now.addingTimeInterval(-30 * day).formatted(.iso8601))
        cursor.startedAt = now.formatted(.iso8601)
    }
    let condition = "updated:>=\(cursor.after) sort:updated-desc"
    let result = try search(query.isEmpty ? "involves:@me \(condition)" : "(\(query)) \(condition)", host: host, page: cursor.page)

    let subjects = (result.nodes ?? []).compactMap(\.self).filter { cursor.seen[$0.url] != $0.updatedAt }
    for subject in subjects { cursor.seen[subject.url] = subject.updatedAt }

    cursor.page = result.pageInfo.hasNextPage ? result.pageInfo.endCursor : nil
    if cursor.page == nil {
        // 遅れて検索に出てくる更新を拾えるように、次回は1日前から調べる。
        let started = cursor.startedAt.flatMap { try? Date($0, strategy: .iso8601) } ?? now
        cursor.after = max(cursor.after, started.addingTimeInterval(-day).formatted(.iso8601))
        cursor.startedAt = nil
        cursor.seen = cursor.seen.filter { $0.value >= cursor.after }
    }
    return Response(items: subjects.map(\.item), events: subjects.flatMap { $0.events(host: host) }, cursor: cursor, hasMore: cursor.page != nil)
}

do {
    let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readToEnd() ?? Data())
    guard request.method == "fetch" else { throw Failure(message: "対応していないmethodです: \(request.method)") }
    FileHandle.standardOutput.write(try JSONEncoder().encode(try fetch(request)))
} catch {
    FileHandle.standardError.write(Data(((error as? Failure)?.message ?? "\(error)").utf8))
    exit(1)
}
