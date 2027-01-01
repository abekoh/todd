import Foundation

/// GitHubのIssueとPRのURL。タスクの `github` に書く。
public enum GitHubLink {
    /// 末尾の `/files` や `#issuecomment-1` を除いて、同じIssueやPRなら同じ文字列にする。
    public static func normalized(_ url: String) -> String? {
        url.trimmingCharacters(in: .whitespaces)
            .wholeMatch(of: /(https:\/\/[A-Za-z0-9.\-]+(?::[0-9]+)?\/[A-Za-z0-9._\-]+\/[A-Za-z0-9._\-]+\/(?:pull|issues)\/[0-9]+)(?:[\/?#]\S*)?/)
            .map { String($0.1) }
    }

    /// `PR app#12` のような短い名前。GitHubプラグインが出来事に付ける名前と同じ形にする。
    public static func label(_ url: String) -> String? {
        guard let parts = normalized(url)?.split(separator: "/").suffix(3).map(String.init) else { return nil }
        return "\(parts[1] == "pull" ? "PR" : "Issue") \(parts[0])#\(parts[2])"
    }

    /// 所有者とリポジトリの名前は、大文字と小文字を区別しない。
    static func isSame(_ lhs: String, _ rhs: String) -> Bool { lhs.lowercased() == rhs.lowercased() }
}

/// プラグインが知らせた、IssueやPRの節目の出来事。Logsに書く。
struct ExternalEvent: Codable, Equatable, Sendable {
    /// 出来事のURL。`subject` に `#` と識別子を付けた形。Logsに書き、二重に書かないための目印にもする。
    let id: String
    /// IssueやPRのURL
    let subject: String
    /// `PR app#12` のような短い名前
    let label: String
    /// 名前に続けて書く文。`をマージした` など
    let text: String
    let occurredAt: Date
    /// PRのもとになったブランチと、それがあるリポジトリ。`github.com/example/app` の形
    let repository: String?
    let branch: String?

    /// 外部から来た値なので、目印として使えないものは捨て、表示する文は1行に整える。
    var cleaned: ExternalEvent? {
        guard GitHubLink.normalized(subject) == subject, id.hasPrefix(subject + "#"),
              id.dropFirst(subject.count + 1).wholeMatch(of: /[A-Za-z0-9_=+\/\-]{1,200}/) != nil else { return nil }
        let label = TimelineStore.singleLine(label, limit: 100), text = TimelineStore.singleLine(text, limit: 200)
        guard !label.isEmpty, !text.isEmpty else { return nil }
        return ExternalEvent(id: id, subject: subject, label: label, text: text, occurredAt: occurredAt, repository: repository, branch: branch)
    }

    var detail: String { "\(TaskBody.link(url: id, title: label)) \(text)" }

    /// タスクのブランチから、同じリポジトリに出されたPRかどうか。
    /// 公開されたブランチからは、だれでも自分のforkにPRを出せるので、出した先も確かめる。
    func isMade(in workspaces: [TaskWorkspace]) -> Bool {
        guard let repository = repository?.lowercased(), let branch, subject.lowercased().hasPrefix("https://\(repository)/pull/") else { return false }
        return workspaces.contains { $0.branch == branch && $0.repository?.lowercased() == repository }
    }
}
