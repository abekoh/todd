import Foundation

/// 本文の固定項目。宣言の順が、本文での並び順になる。
public enum FixedSection: String, CaseIterable, Codable, Sendable {
    case context = "Context"
    case goal = "Goal"
    case links = "Links"
    case status = "Status"
    case nextAction = "Next Action"
    case logs = "Logs"

    var heading: String { "## \(rawValue)" }

    /// 書いてよい行数。決めていない項目では `nil`。
    var lineLimit: Int? {
        switch self {
        case .goal: 1
        case .status, .nextAction: 3
        case .context, .links, .logs: nil
        }
    }
}

/// 本文の `---` より後ろにあるNoteの1つ。
public struct TaskNote: Codable, Equatable, Sendable {
    /// AIが書いたNoteの、見出しの下に付ける印
    public static let aiTag = "#ai-generated"
    /// 先頭にある、オーナー専用のNote
    public static let first = TaskNote("# Note")

    /// 印と見出しを含む全体。前後の空行は含まない。
    public let text: String

    public init(_ text: String) { self.text = TaskBody.trimmed(text) }

    /// AIが書くNote。印と見出しは、`content` に書かれていても重ねない。
    public init(aiTitle title: String, content: String) {
        var lines = TaskBody.lines(TaskBody.trimmed(content))
        while let line = lines.first, line.allSatisfy(\.isWhitespace) || ["# \(title)", Self.aiTag].contains(TaskBody.trimmingTrailingSpaces(line)) {
            lines.removeFirst()
        }
        self.init("# \(title)\n\(Self.aiTag)\n\n" + lines.joined(separator: "\n"))
    }

    /// 先頭の見出しのすぐ下に印があるか。間の空行は無視する。
    public var isAIGenerated: Bool {
        let lines = TaskBody.lines(text).filter { !$0.allSatisfy(\.isWhitespace) }
        return lines.count > 1 && lines[0].hasPrefix("# ") && TaskBody.trimmingTrailingSpaces(lines[1]) == Self.aiTag
    }

    /// 最初の `# 見出し`。なければ `nil`。
    public var title: String? {
        var fence = TaskBody.Fence()
        for line in TaskBody.lines(text) where !fence.consume(line) {
            guard line.hasPrefix("# ") else { continue }
            let title = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { return title }
        }
        return nil
    }

    /// 印と見出しのほかに、何か書かれているか
    public var hasContent: Bool {
        TaskBody.lines(text).contains { line in
            !line.allSatisfy(\.isWhitespace) && TaskBody.trimmingTrailingSpaces(line) != Self.aiTag && line != title.map { "# \($0)" }
        }
    }
}

/// ログの表の1行
public struct LogEntry: Codable, Equatable, Sendable {
    public let timestamp: String
    /// 操作が行われた場所
    public let from: String
    public let detail: String

    static let header = ["| Timestamp | From | Detail |", "|---|---|---|"]

    var row: String { "| " + [timestamp, from, detail].map(Self.escape).joined(separator: " | ") + " |" }

    private static func escape(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            .replacing("\\", with: "\\\\").replacing("|", with: "\\|")
    }

    init(timestamp: String, from: String, detail: String) { (self.timestamp, self.from, self.detail) = (timestamp, from, detail) }

    /// 見出しと区切りの行や、3列でない行では `nil`。
    init?(row: String) {
        let row = row.trimmingCharacters(in: .whitespaces)
        guard row.hasPrefix("|") else { return nil }
        var cells: [String] = [], cell = "", isEscaped = false
        for character in row.dropFirst() {
            if isEscaped {
                cell += character == "|" || character == "\\" ? String(character) : "\\\(character)"
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if character == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
        }
        guard cells.count == 3, cells[0] != "Timestamp", !cells.allSatisfy({ $0.wholeMatch(of: /:?-+:?/) != nil }) else { return nil }
        self.init(timestamp: cells[0], from: cells[1], detail: cells[2])
    }
}

/// 固定項目とNoteからなるタスクの本文。指定した部分だけを書き換え、ほかは元の文字列を保つ。
///
/// 固定項目とNote、NoteとNoteは、コードブロックの外にある `---` の行で区切る。
public struct TaskBody: Equatable, Sendable {
    public private(set) var text: String

    public init(_ text: String) {
        self.text = text
    }

    public static let template = TaskBody(
        FixedSection.allCases.map(\.heading).joined(separator: "\n") + "\n\n---\n\(TaskNote.first.text)\n"
    )

    // MARK: 書式

    /// `--body-file` の書式の説明。コマンドの使い方とエラーに載せる。
    public static let format = """
        本文には、次の6つの見出しをすべて、この順で書いてください。内容のない項目も見出しは残します。

        \(template.text)
        Goalは1行、StatusとNext Actionは3行以内で書きます。
        """

    /// AIなどが渡した本文の全体に、固定項目の見出しが決まった順でそろっているかを確かめる。画面での編集では使わない。
    public func validateFormat() throws {
        let sections = Structure(Self.lines(text)).sections
        let missing = FixedSection.allCases.filter { sections[$0] == nil }
        let positions = FixedSection.allCases.compactMap { sections[$0]?.lowerBound }
        let reason: String
        if !missing.isEmpty {
            reason = "本文に見出しがありません: \(missing.map(\.heading).joined(separator: "、"))"
        } else if positions != positions.sorted() {
            reason = "本文の見出しの順番が違います"
        } else {
            return
        }
        throw ToddError(.invalidInput, "\(reason)\n\(Self.format)")
    }

    /// 決めた行数を超えた項目の警告。空行は数えない。
    public func lengthWarnings(in sections: [FixedSection] = FixedSection.allCases) -> [String] {
        sections.compactMap { section in
            guard let limit = section.lineLimit else { return nil }
            let count = Self.lines(self.section(section) ?? "").count { !$0.allSatisfy(\.isWhitespace) }
            return count > limit ? "\(section.rawValue)が\(count)行あります。\(limit)行以内で書いてください" : nil
        }
    }

    // MARK: 固定項目

    public func section(_ section: FixedSection) -> String? {
        let lines = Self.lines(text)
        guard let range = Structure(lines).sections[section] else { return nil }
        return Self.trimmed(lines[range.dropFirst()])
    }

    public mutating func setSection(_ section: FixedSection, to content: String) throws {
        let content = Self.trimmed(content)
        try Self.validate(content, for: section)

        var lines = Self.lines(text)
        let structure = Structure(lines)
        let block = [section.heading] + (content.isEmpty ? [] : Self.lines(content)) + [""]
        if let range = structure.sections[section] {
            lines.replaceSubrange(range, with: block)
        } else {
            let following = FixedSection.allCases.drop { $0 != section }.dropFirst()
            let position = following.compactMap { structure.sections[$0]?.lowerBound }.min()
                ?? structure.separators.first ?? lines.count
            // 前の行につながると、見出しとして読めない書き方もある。
            let needsBlank = position > 0 && !lines[position - 1].isEmpty && !lines[position - 1].hasPrefix("## ")
            lines.insert(contentsOf: (needsBlank ? [""] : []) + block, at: position)
        }
        text = lines.joined(separator: "\n")
    }

    public mutating func appendToSection(_ section: FixedSection, _ content: String) throws {
        let current = self.section(section) ?? ""
        let addition = Self.trimmed(content)
        try setSection(section, to: current.isEmpty ? addition : current + "\n" + addition)
    }

    /// 書き込むと本文の区切りが変わってしまう内容を拒否する。
    private static func validate(_ content: String, for section: FixedSection) throws {
        if section == .goal, content.contains(where: \.isNewline) {
            throw ToddError(.invalidInput, "Goalは1行で書いてください")
        }
        var fence = Fence()
        for line in lines(content) where !fence.consume(line) {
            if FixedSection.allCases.contains(where: { $0.heading == trimmingTrailingSpaces(line) }) {
                throw ToddError(.invalidInput, "固定項目の見出し「\(line)」は、項目の内容に含められません")
            }
            if isRule(line) {
                throw ToddError(.invalidInput, "固定項目の中では「---」を使えません。Noteとの区切りになります。線を引くには「***」を使ってください")
            }
        }
        try requireClosed(fence)
    }

    private static func requireClosed(_ fence: Fence) throws {
        if fence.isOpen { throw ToddError(.invalidInput, "閉じていないコードブロックがあります") }
    }

    // MARK: Note

    public var notes: [TaskNote] {
        let lines = Self.lines(text), separators = Structure(lines).separators
        return separators.enumerated().map { position, start in
            let end = position + 1 < separators.count ? separators[position + 1] : lines.count
            return TaskNote(lines[(start + 1)..<end].joined(separator: "\n"))
        }
    }

    /// 先頭がオーナーのNoteになるように補ったもの。画面と、Noteの書き換えで使う。
    public var completeNotes: [TaskNote] {
        let notes = notes
        return notes.first?.isAIGenerated == false ? notes : [.first] + notes
    }

    /// Noteの全体を置き換える。固定項目は変えない。
    mutating func setNotes(_ notes: [TaskNote]) {
        let lines = Self.lines(text)
        let fixed = lines[..<(Structure(lines).separators.first ?? lines.count)].joined(separator: "\n")
        // 区切りの直前に文字があると、その行の見出しとして解釈される。
        let gap = fixed.isEmpty || fixed.hasSuffix("\n\n") ? "" : fixed.hasSuffix("\n") ? "\n" : "\n\n"
        text = fixed + gap + notes.map { "---\n\($0.text)\n" }.joined(separator: "\n")
    }

    /// 書かれた内容を、区切りの `---` で分けたNote。
    public static func notes(in content: String) throws -> [TaskNote] {
        var fence = Fence(), parts: [[String]] = [[]]
        for line in lines(content) {
            if !fence.consume(line), isRule(line) { parts.append([]) } else { parts[parts.count - 1].append(line) }
        }
        try requireClosed(fence)
        return parts.map { TaskNote($0.joined(separator: "\n")) }
    }

    // MARK: ログ

    public var logs: [LogEntry] { Self.lines(section(.logs) ?? "").compactMap(LogEntry.init(row:)) }

    /// 表の末尾に1行加える。
    mutating func appendLog(_ entry: LogEntry) throws {
        let current = section(.logs) ?? ""
        let hasTable = Self.lines(current).contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("|---") }
        try setSection(.logs, to: current + (hasTable ? "\n" : (current.isEmpty ? "" : "\n\n") + LogEntry.header.joined(separator: "\n") + "\n") + entry.row)
    }

    /// 日時の順になる位置に1行加える。あとから知った出来事に使う。
    mutating func insertLog(_ entry: LogEntry) throws {
        var lines = Self.lines(section(.logs) ?? "")
        guard let next = lines.firstIndex(where: { LogEntry(row: $0).map { $0.timestamp > entry.timestamp } ?? false }) else {
            return try appendLog(entry)
        }
        lines.insert(entry.row, at: next)
        try setSection(.logs, to: lines.joined(separator: "\n"))
    }

    // MARK: リンク

    /// `[[ID|表示名]]` の形で書かれた、ほかのタスクへのリンク。
    public var linkedTaskIDs: Set<String> {
        Set(text.matches(of: /\[\[([0-9a-f-]{36})(?:\|[^\]\n]*)?\]\]/).map { String($0.1) }.filter(UUIDv7.isValid))
    }

    /// 別のタスクへのリンクの書式
    public static func link(to id: String, title: String) -> String {
        "[[\(id)|\(linkLabel(title))]]"
    }

    /// 外部のURLへのリンク。括弧や角括弧がそのままだと途中で終わってしまうので、置き換える。
    public static func link(url: String, title: String) -> String {
        let label = title.components(separatedBy: .newlines).joined(separator: " ")
            .replacing("\\", with: "\\\\").replacing("[", with: "\\[").replacing("]", with: "\\]")
        return "[\(label)](\(linkDestination(url)))"
    }

    static func linkDestination(_ url: String) -> String {
        url.replacing("(", with: "%28").replacing(")", with: "%29")
    }

    private static func linkLabel(_ title: String) -> String {
        title.replacing(/[\[\]|\n]/, with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// リンクの表示名を、リンク先の現在のタイトルに置き換える。リンク先が見つからなければ変えない。
    public func updatingLinkLabels(_ title: (String) -> String?) -> TaskBody {
        TaskBody(text.replacing(/\[\[([0-9a-f-]{36})(?:\|[^\]\n]*)?\]\]/) { match in
            title(String(match.1)).map { Self.link(to: String(match.1), title: $0) } ?? String(match.0)
        })
    }

    public struct ReferenceLink: Equatable, Sendable {
        public let title: String
        public enum Destination: Equatable, Sendable {
            case url(URL)
            case task(String)
        }
        public let destination: Destination
        public var url: URL? {
            if case .url(let url) = destination { return url }
            return nil
        }
        /// 指定したIssueかPRへのリンクかどうか。`/files` などの違いは無視する。
        func isGitHub(_ target: String) -> Bool {
            url.flatMap { GitHubLink.normalized($0.absoluteString) }.map { GitHubLink.isSame($0, target) } ?? false
        }
        /// 書かれている行。どのリンクを変えるかを示すために使う。
        public let line: String
    }

    /// Linksの項目にあるリンク。1行に1つとし、題名のないURLだけの行も読む。
    public var referenceLinks: [ReferenceLink] {
        Self.lines(section(.links) ?? "").compactMap { line in
            if let match = line.wholeMatch(of: /\s*-\s+\[\[([0-9a-f-]{36})(?:\|([^\]\n]*))?\]\]\s*/),
               UUIDv7.isValid(String(match.1)) {
                return ReferenceLink(title: String(match.2 ?? match.1), destination: .task(String(match.1)), line: line)
            }
            if let match = line.firstMatch(of: /\[((?:\\.|[^\]\\])*)\]\(([^\s()]+)\)/) {
                guard let url = URL(string: String(match.2)), url.scheme != nil else { return nil }
                return ReferenceLink(title: String(match.1).replacing(/\\([\[\]\\])/) { String($0.1) }, destination: .url(url), line: line)
            }
            guard let match = line.firstMatch(of: /(?:https?:\/\/|mailto:)[^\s<>]+/), let url = URL(string: String(match.0)) else { return nil }
            return ReferenceLink(title: String(match.0), destination: .url(url), line: line)
        }
    }

    /// リンクの行を置き換える。`replacement` が `nil` なら消す。すでに変わっていれば `false` を返す。
    mutating func replaceLink(_ link: ReferenceLink, with replacement: String?) throws -> Bool {
        var lines = Self.lines(section(.links) ?? "")
        guard let index = lines.firstIndex(of: link.line) else { return false }
        if let replacement { lines[index] = replacement } else { lines.remove(at: index) }
        try setSection(.links, to: lines.joined(separator: "\n"))
        return true
    }

    // MARK: 行の扱い

    /// 復帰文字も改行として扱う。残すと、検査では1行に見えた「---」が、ファイルを読み直したときに区切りになる。
    static func lines(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: false) { ["\n", "\r\n", "\r"].contains($0) }.map(String.init)
    }

    public static func trimmed(_ text: String) -> String { trimmed(lines(text)[...]) }

    private static func trimmed(_ lines: ArraySlice<String>) -> String {
        var lines = lines
        while let line = lines.first, line.allSatisfy(\.isWhitespace) { lines.removeFirst() }
        while let line = lines.last, line.allSatisfy(\.isWhitespace) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    static func trimmingTrailingSpaces(_ line: String) -> String {
        var line = line
        while line.last?.isWhitespace == true { line.removeLast() }
        return line
    }

    private static func isRule(_ line: String) -> Bool { trimmingTrailingSpaces(line) == "---" }

    private struct Structure {
        /// 見出しの行を含む、各項目の範囲
        var sections: [FixedSection: Range<Int>] = [:]
        /// 固定項目とNote、NoteとNoteを分ける `---` の行
        var separators: [Int] = []

        init(_ lines: [String]) {
            var fence = Fence()
            var headings: [(FixedSection, Int)] = []
            for (index, raw) in lines.enumerated() where !fence.consume(raw) {
                if isRule(raw) {
                    separators.append(index)
                } else if separators.isEmpty, let section = FixedSection.allCases.first(where: { $0.heading == trimmingTrailingSpaces(raw) }),
                          !headings.contains(where: { $0.0 == section }) {
                    headings.append((section, index))
                }
            }
            let end = separators.first ?? lines.count
            for (position, heading) in headings.enumerated() {
                let next = position + 1 < headings.count ? headings[position + 1].1 : end
                sections[heading.0] = heading.1..<next
            }
        }
    }

    /// コードブロックの内側かどうかを、行を順に読みながら判定する。
    fileprivate struct Fence {
        private var opening: (character: Character, count: Int)?

        var isOpen: Bool { opening != nil }

        /// 行がコードブロックの一部(囲みの行を含む)なら `true` を返す。
        mutating func consume(_ line: String) -> Bool {
            let indent = line.prefix { $0 == " " }.count
            let content = line.dropFirst(indent)
            guard indent <= 3, let character = content.first, character == "`" || character == "~" else {
                return isOpen
            }
            let count = content.prefix { $0 == character }.count
            let rest = content.dropFirst(count)
            if let opening {
                if character == opening.character, count >= opening.count, rest.allSatisfy(\.isWhitespace) {
                    self.opening = nil
                }
                return true
            }
            guard count >= 3, character == "~" || !rest.contains("`") else { return false }
            opening = (character, count)
            return true
        }
    }
}
