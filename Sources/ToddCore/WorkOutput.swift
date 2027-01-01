import Foundation

/// PR以外の成果物。タスクの `outputs` に書く。参考にした資料は、Linksに書く。
public struct WorkOutput: Codable, Equatable, Hashable, Sendable {
    public var url: String
    public var title: String
    /// 登録したAIが受け持つリポジトリ。リポジトリが複数あるタスクで、確認を伝える相手を選ぶために使う。
    public var repository: String?
    /// オーナーが確認した日時。まだなら `nil`。
    public var confirmedAt: Date?

    public init(url: String, title: String, repository: String? = nil, confirmedAt: Date? = nil) {
        (self.url, self.title, self.repository, self.confirmedAt) = (url, title, repository, confirmedAt)
    }

    public var isConfirmed: Bool { confirmedAt != nil }

    static func validURL(_ text: String) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 2000, !text.contains(where: \.isWhitespace), let url = URL(string: text),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.isEmpty == false else {
            throw ToddError(.invalidInput, "成果物には、httpかhttpsのURLを指定してください: \(text.prefix(200))")
        }
        if let link = GitHubLink.normalized(text), link.contains("/pull/") {
            throw ToddError(.invalidInput, "PRは todd task github add で登録してください: \(link)")
        }
        return text
    }
}

extension TaskStore {
    /// 成果物を登録する。同じURLがあれば題名を変え、中身も変わったものとみなして、確認をやり直してもらう。
    @discardableResult
    public func addOutput(_ id: String, url: String, title: String, repository: String? = nil) throws -> TaskItem {
        let url = try WorkOutput.validURL(url), title = TimelineStore.singleLine(title, limit: 200)
        guard !title.isEmpty else { throw ToddError(.invalidInput, "成果物の題名を指定してください") }
        return try editOutputs(id) { outputs in
            let output = WorkOutput(url: url, title: title, repository: repository)
            if let index = outputs.firstIndex(where: { $0.url == url }) { outputs[index] = output } else { outputs.append(output) }
        }
    }

    /// オーナーが確認したことを記録する。確認済みなら、日時を変えない。
    @discardableResult
    public func confirmOutput(_ id: String, url: String) throws -> TaskItem {
        let date = currentDate
        return try editOutputs(id) { outputs in
            let index = try Self.index(of: url, in: outputs)
            if outputs[index].confirmedAt == nil { outputs[index].confirmedAt = date }
        }
    }

    @discardableResult
    public func removeOutput(_ id: String, url: String) throws -> TaskItem {
        try editOutputs(id) { $0.remove(at: try Self.index(of: url, in: $0)) }
    }

    private static func index(of url: String, in outputs: [WorkOutput]) throws -> Int {
        guard let index = outputs.firstIndex(where: { $0.url == url.trimmingCharacters(in: .whitespacesAndNewlines) }) else {
            throw ToddError(.notFound, "登録されていない成果物です: \(url)")
        }
        return index
    }
}
