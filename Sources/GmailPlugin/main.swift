// Gmailのメールを取得するTODDのプラグイン。認証とAPIの呼び出しは `gws` に任せる。
import Foundation

struct Failure: Error { let message: String }
/// Gmailの1分あたりの利用上限に達した。
struct RateLimited: Error {}

struct Cursor: Codable {
    /// 検索条件が変わったら、最初から取り直す。
    var query: String
    /// これ以降に届いたメールを調べる(UNIX時刻)
    var after: Int
    /// 取得済みのメール
    var seen: [String]
}

struct Request: Decodable {
    struct Settings: Decodable { let query: String?, account: Int? }
    let method: String
    let settings: Settings
    let cursor: Cursor?
}

struct Response: Encodable {
    struct Item: Encodable {
        let externalId: String, occurredAt: String, title: String, summary: String, author: String?, url: String
    }
    let items: [Item]
    let cursor: Cursor
    let hasMore: Bool
}

struct MessageList: Decodable {
    struct Reference: Decodable { let id: String }
    let messages: [Reference]?
    let nextPageToken: String?
}

struct Message: Decodable {
    struct Payload: Decodable {
        struct Header: Decodable { let name: String, value: String }
        let headers: [Header]?
    }
    let id: String
    let internalDate: String
    let snippet: String?
    let payload: Payload?

    func header(_ name: String) -> String? {
        payload?.headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

struct ErrorOutput: Decodable {
    struct Detail: Decodable { let code: Int?, message: String? }
    let error: Detail
}

let day = 24 * 3600
/// 1回に取得する件数。1件に1秒近くかかることがあり、TODDは60秒で打ち切る。
let batchSize = 200

/// 見つからなければ `nil` を返す。
func gmail<Value: Decodable>(_ method: String, _ parameters: [String: Any], as type: Value.Type) throws -> Value? {
    let process = Process(), output = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = [
        "gws", "gmail", "users", "messages", method,
        "--params", String(decoding: try JSONSerialization.data(withJSONObject: parameters), as: UTF8.self),
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    if process.terminationStatus == 0 { return try JSONDecoder().decode(Value.self, from: data) }

    let detail = (try? JSONDecoder().decode(ErrorOutput.self, from: data))?.error
    if detail?.code == 404 { return nil }
    if process.terminationStatus == 2 || detail?.code == 401 {
        throw Failure(message: "Googleに認証できません。ターミナルで gws auth login を実行してください")
    }
    let message = detail?.message?.lowercased() ?? ""
    if detail?.code == 429 || message.contains("quota exceeded") || message.contains("rate limit") { throw RateLimited() }
    throw Failure(message: "gwsが失敗しました: \(detail?.message ?? "終了コード \(process.terminationStatus)")")
}

/// 条件に合うメールのIDを、新しい順に返す。
func search(_ query: String, after: Int) throws -> [String] {
    var ids: [String] = [], token: String?
    for _ in 0..<20 {
        var parameters: [String: Any] = [
            "userId": "me", "maxResults": 500, "fields": "messages/id,nextPageToken",
            "q": query.isEmpty ? "after:\(after)" : "(\(query)) after:\(after)",
        ]
        parameters["pageToken"] = token
        let page = try gmail("list", parameters, as: MessageList.self)
        ids += page?.messages?.map(\.id) ?? []
        token = page?.nextPageToken
        if token == nil { break }
    }
    return ids
}

/// 並行して取得する。取得するまでの間に消えたメールは `messages` に含めない。
/// 利用上限に達したら、そこまでに取得できた分を返す。`done` は調べ終えたメールのID。
func load(_ ids: [String]) throws -> (messages: [Message], done: [String]) {
    let queue = OperationQueue(), lock = NSLock()
    queue.maxConcurrentOperationCount = 8
    nonisolated(unsafe) var results: [String: Message?] = [:]
    nonisolated(unsafe) var failure: (any Error)?
    for id in ids {
        queue.addOperation {
            if lock.withLock({ failure != nil }) { return }
            do {
                let message = try gmail("get", [
                    "userId": "me", "id": id, "format": "metadata", "metadataHeaders": ["Subject", "From"],
                    "fields": "id,internalDate,snippet,payload/headers",
                ], as: Message.self)
                lock.withLock { _ = results.updateValue(message, forKey: id) }
            } catch {
                lock.withLock {
                    // 上限以外の失敗を優先して伝える。
                    if failure == nil || failure is RateLimited { failure = error }
                }
            }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    if let failure, !(failure is RateLimited) || results.isEmpty { throw failure }
    return (ids.compactMap { results[$0] ?? nil }, ids.filter { results.keys.contains($0) })
}

/// `"名前" <アドレス>` から名前を取り出す。名前がなければアドレスを返す。
func name(_ sender: String) -> String {
    guard let match = sender.wholeMatch(of: /\s*(.*?)\s*<([^<>]*)>\s*/) else { return sender }
    let name = match.1.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
    return name.isEmpty ? String(match.2) : name
}

/// Gmailの抜粋はHTMLの文字参照を含む。
func unescape(_ text: String) -> String {
    let names = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
    return text.replacing(/&(?:#(\d{1,7})|#[xX]([0-9a-fA-F]{1,6})|(\w{2,4}));/) { match in
        let code = match.1.flatMap { UInt32($0) } ?? match.2.flatMap { UInt32($0, radix: 16) }
        return code.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? match.3.flatMap { names[String($0)] } ?? String(match.0)
    }
}

func fetch(_ request: Request) throws -> Response {
    let query = (request.settings.query ?? "").trimmingCharacters(in: .whitespaces)
    let now = Int(Date().timeIntervalSince1970)
    let cursor = request.cursor.flatMap { $0.query == query ? $0 : nil }
    // TODDは30日で項目を消すので、それより古いメールは調べない。
    let after = max(cursor?.after ?? 0, now - 30 * day)
    let ids = try search(query, after: after)
    let seen = Set(cursor?.seen ?? [])
    let unseen = ids.filter { !seen.contains($0) }
    let batch = Array(unseen.prefix(batchSize))
    let (messages, done) = try load(batch)
    let isComplete = done.count == unseen.count

    let items = messages.map { message in
        Response.Item(
            externalId: message.id,
            occurredAt: Date(timeIntervalSince1970: (Double(message.internalDate) ?? 0) / 1000).formatted(.iso8601),
            title: message.header("Subject") ?? "", summary: unescape(message.snippet ?? ""),
            author: message.header("From").map(name),
            url: "https://mail.google.com/mail/u/\(request.settings.account ?? 0)/#all/\(message.id)"
        )
    }
    let known = seen.union(done)
    return Response(
        items: items,
        cursor: Cursor(
            // 遅れて検索に出てくるメールを拾えるように、次回は1日前から調べる。
            query: query, after: isComplete ? max(after, now - day) : after, seen: ids.filter(known.contains)
        ),
        // 上限に達したときは、すぐに続けずに次の定期実行を待つ。
        hasMore: !isComplete && done.count == batch.count
    )
}

do {
    let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readToEnd() ?? Data())
    guard request.method == "fetch" else { throw Failure(message: "対応していないmethodです: \(request.method)") }
    FileHandle.standardOutput.write(try JSONEncoder().encode(try fetch(request)))
} catch {
    let message = error is RateLimited
        ? "Gmailの利用上限に達しました。時間をおいて自動で取得し直します" : (error as? Failure)?.message ?? "\(error)"
    FileHandle.standardError.write(Data(message.utf8))
    exit(1)
}
