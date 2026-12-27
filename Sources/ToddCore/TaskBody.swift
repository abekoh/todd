import Foundation

/// 本文の固定項目。宣言の順が、本文での並び順になる。
public enum FixedSection: String, CaseIterable, Codable, Sendable {
    case background = "背景"
    case goal = "ゴール"
    case situation = "状況"
    case nextAction = "Next Action"
    case links = "参考リンク"
    case log = "ログ"

    var heading: String { "## \(rawValue)" }
}

/// 固定項目とメモからなるタスクの本文。指定した部分だけを書き換え、ほかは元の文字列を保つ。
public struct TaskBody: Equatable, Sendable {
    public private(set) var text: String

    public init(_ text: String) {
        self.text = text
    }

    public static let template = TaskBody(
        FixedSection.allCases.map(\.heading).joined(separator: "\n") + "\n\n---\n\n"
    )

    public func section(_ section: FixedSection) -> String? {
        let lines = Self.lines(text)
        guard let range = Structure(lines).sections[section] else { return nil }
        return Self.trimmed(lines[range.dropFirst()])
    }

    public var memo: String {
        let lines = Self.lines(text)
        guard let separator = Structure(lines).separator else { return "" }
        return Self.trimmed(lines[(separator + 1)...])
    }

    /// 固定項目とメモを分ける行の直後までの長さ(UTF-16)。区切りの後に改行がなければ `nil` を返す。
    public var fixedPartLength: Int? {
        let lines = Self.lines(text)
        guard let separator = Structure(lines).separator, separator + 1 < lines.count else { return nil }
        return lines[...separator].reduce(0) { $0 + $1.utf16.count + 1 }
    }

    mutating func setMemo(_ memo: String) {
        let lines = Self.lines(text)
        guard let separator = Structure(lines).separator else { return }
        text = lines[...separator].joined(separator: "\n") + "\n\n" + memo + (memo.isEmpty ? "" : "\n")
    }

    /// 同じ `base` から別々に変えた2つの本文を、項目ごとに合わせる。同じ項目を両方で変えていれば `self` を残す。
    public func merging(_ theirs: TaskBody, base: TaskBody) -> TaskBody {
        if theirs == base || theirs == self { return self }
        if self == base { return theirs }
        var result = self
        for section in FixedSection.allCases {
            let original = base.section(section), other = theirs.section(section)
            guard self.section(section) == original, let other, other != original else { continue }
            // 区切りを壊す内容が外部で書かれていたら、その項目は合わせない。
            try? result.setSection(section, to: other)
        }
        if memo == base.memo, theirs.memo != base.memo { result.setMemo(theirs.memo) }
        return result
    }

    public mutating func setSection(_ section: FixedSection, to content: String) throws {
        let content = Self.trimmed(Self.lines(content)[...])
        try Self.validate(content, for: section)

        var lines = Self.lines(text)
        let structure = Structure(lines)
        let block = [section.heading] + (content.isEmpty ? [] : Self.lines(content)) + [""]
        if let range = structure.sections[section] {
            lines.replaceSubrange(range, with: block)
        } else {
            let following = FixedSection.allCases.drop { $0 != section }.dropFirst()
            let position = following.compactMap { structure.sections[$0]?.lowerBound }.min()
                ?? structure.separator ?? lines.count
            lines.insert(contentsOf: block, at: position)
        }
        text = lines.joined(separator: "\n")
    }

    public mutating func appendToSection(_ section: FixedSection, _ content: String) throws {
        let current = self.section(section) ?? ""
        let addition = Self.trimmed(Self.lines(content)[...])
        try setSection(section, to: current.isEmpty ? addition : current + "\n" + addition)
    }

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
        public let url: URL
    }

    /// 参考リンクの項目にあるMarkdownのリンク
    public var referenceLinks: [ReferenceLink] {
        (section(.links) ?? "").matches(of: /\[((?:\\.|[^\]\\])*)\]\(([^\s()]+)\)/).compactMap { match in
            guard let url = URL(string: String(match.2)), url.scheme != nil else { return nil }
            return ReferenceLink(title: String(match.1).replacing(/\\([\[\]\\])/) { String($0.1) }, url: url)
        }
    }

    /// 書き込むと本文の区切りが変わってしまう内容を拒否する。
    private static func validate(_ content: String, for section: FixedSection) throws {
        var fence = Fence()
        for line in lines(content) {
            let isCode = fence.consume(line)
            if isCode { continue }
            if FixedSection.allCases.contains(where: { $0.heading == trimmingTrailingSpaces(line) }) {
                throw ToddError(.invalidInput, "固定項目の見出し「\(line)」は、項目の内容に含められません")
            }
            if section == .log, trimmingTrailingSpaces(line) == "---" {
                throw ToddError(.invalidInput, "ログの中では「---」を使えません。メモとの区切りとして扱われます")
            }
        }
        if fence.isOpen {
            throw ToddError(.invalidInput, "閉じていないコードブロックがあります")
        }
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func trimmed(_ lines: ArraySlice<String>) -> String {
        var lines = lines
        while let line = lines.first, line.allSatisfy(\.isWhitespace) { lines.removeFirst() }
        while let line = lines.last, line.allSatisfy(\.isWhitespace) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private static func trimmingTrailingSpaces(_ line: String) -> String {
        var line = line
        while line.last?.isWhitespace == true { line.removeLast() }
        return line
    }

    private struct Structure {
        /// 見出しの行を含む、各項目の範囲
        var sections: [FixedSection: Range<Int>] = [:]
        /// 固定項目とメモを分ける `---` の行
        var separator: Int?

        init(_ lines: [String]) {
            var fence = Fence()
            var headings: [(FixedSection, Int)] = []
            var firstRule: Int?
            for (index, raw) in lines.enumerated() {
                if fence.consume(raw) { continue }
                let line = trimmingTrailingSpaces(raw)
                if let section = FixedSection.allCases.first(where: { $0.heading == line }) {
                    if !headings.contains(where: { $0.0 == section }) { headings.append((section, index)) }
                } else if line == "---" {
                    if firstRule == nil { firstRule = index }
                    if headings.contains(where: { $0.0 == .log }) {
                        separator = index
                        break
                    }
                }
            }
            // ログの見出しがなければ、最初の区切りをメモの始まりとみなす。
            if separator == nil, !headings.contains(where: { $0.0 == .log }) {
                separator = firstRule
                headings.removeAll { $0.1 > firstRule ?? .max }
            }
            let end = separator ?? lines.count
            for (position, heading) in headings.enumerated() {
                let next = position + 1 < headings.count ? headings[position + 1].1 : end
                sections[heading.0] = heading.1..<next
            }
        }
    }

    /// コードブロックの内側かどうかを、行を順に読みながら判定する。
    private struct Fence {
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
