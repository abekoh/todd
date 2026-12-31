import AppKit
import ToddCore

/// 記法の文字を残したまま、Markdownに装飾を付ける。
@MainActor
enum MarkdownStyler {
    static let taskLinkScheme = "todd-task"
    /// 添付のリンクは相対パスなので、クリックを受け取れるように、このスキームを付ける。
    static let attachmentScheme = "todd-attachment"

    private static func destination(_ text: String) -> URL? {
        guard text.hasPrefix(Attachment.linkPrefix) else { return URL(string: text).flatMap { $0.scheme == nil ? nil : $0 } }
        // 日本語が混じったままURLにすると、すでに置き換えてある文字まで、もう一度置き換えられる。
        return text.removingPercentEncoding?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            .flatMap { URL(string: "\(attachmentScheme):\($0)") }
    }

    static func baseAttributes(_ appearance: AppearanceConfiguration, size: CGFloat = 14) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = size < 14 ? 3 : 4
        return [.font: NSFont.systemFont(ofSize: size), .foregroundColor: appearance.text, .paragraphStyle: paragraph]
    }

    private static let heading = expression("^(#{1,6})[ \\t]+.*$")
    private static let marker = expression("^[ \\t]*([-*+]|\\d+[.)])[ \\t]+(\\[[ xX]\\][ \\t])?")
    private static let quote = expression("^[ \\t]*>.*$")
    private static let rule = expression("^---[ \\t]*$")
    private static let comment = expression("<!--[\\s\\S]*?-->")
    private static let bold = expression("(\\*\\*|__)(?=\\S)(.+?)(?<=\\S)\\1")
    private static let inlineCode = expression("(`+)[^`\\n]+?\\1")
    private static let link = expression("\\[((?:\\\\.|[^\\]\\\\\\n])*)\\]\\(([^\\s()]+)\\)")
    private static let bareURL = expression("(?<![(\\w])https?://[^\\s<>()「」、。]+")
    private static let taskLink = expression("\\[\\[([0-9a-f-]{36})\\|([^\\]\\n]*)\\]\\]")
    private static let fence = expression("^ {0,3}(```+|~~~+)[^\\n]*\\n[\\s\\S]*?(?:^ {0,3}\\1[ \\t]*$|\\z)")

    /// 装飾を付け直し、見えなくした範囲(タスクのリンクのID)を返す。
    @discardableResult
    static func apply(to storage: NSTextStorage, _ appearance: AppearanceConfiguration, size: CGFloat = 14) -> [NSRange] {
        let text = storage.string
        let all = NSRange(location: 0, length: storage.length)
        var concealed: [NSRange] = []

        storage.beginEditing()
        defer { storage.endEditing() }
        storage.setAttributes(baseAttributes(appearance, size: size), range: all)

        func each(_ expression: NSRegularExpression, _ body: (NSTextCheckingResult) -> Void) {
            expression.enumerateMatches(in: text, range: all) { match, _, _ in match.map(body) }
        }
        func dim(_ range: NSRange) {
            storage.addAttribute(.foregroundColor, value: appearance.tertiaryText, range: range)
        }

        each(heading) { match in
            let size = size + [6, 2, 1][min(match.range(at: 1).length, 3) - 1]
            storage.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: size), range: match.range)
            dim(match.range(at: 1))
        }
        each(marker) { storage.addAttribute(.foregroundColor, value: appearance.secondaryText, range: $0.range) }
        each(quote) { storage.addAttribute(.foregroundColor, value: appearance.secondaryText, range: $0.range) }
        each(rule) { dim($0.range) }
        each(bold) { match in
            storage.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: size), range: match.range(at: 2))
        }
        each(link) { match in
            guard let url = destination((text as NSString).substring(with: match.range(at: 2))) else { return }
            dim(match.range)
            storage.addAttribute(.link, value: url, range: match.range(at: 1))
        }
        each(bareURL) { match in
            guard let url = URL(string: (text as NSString).substring(with: match.range)) else { return }
            storage.addAttribute(.link, value: url, range: match.range)
        }
        each(taskLink) { match in
            let id = (text as NSString).substring(with: match.range(at: 1))
            let label = match.range(at: 2)
            guard label.length > 0, let url = URL(string: "\(taskLinkScheme):\(id)") else { return }
            let opening = NSRange(location: match.range.location, length: label.location - match.range.location)
            let closing = NSRange(location: NSMaxRange(label), length: 2)
            for range in [opening, closing] {
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear], range: range)
                concealed.append(range)
            }
            storage.addAttribute(.link, value: url, range: label)
        }
        let code: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular),
            .foregroundColor: appearance.text, .backgroundColor: NSColor.quaternarySystemFill,
        ]
        for expression in [inlineCode, fence] {
            each(expression) { match in
                storage.removeAttribute(.link, range: match.range)
                storage.addAttributes(code, range: match.range)
                concealed.removeAll { NSIntersectionRange($0, match.range).length > 0 }
            }
        }
        each(comment) { dim($0.range) }
        return concealed
    }

    private static func expression(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    }
}
