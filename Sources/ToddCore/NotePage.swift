import Foundation

/// NoteかDaily Noteを、読むために表示するときの内容。
public enum NotePage: Equatable, Sendable {
    /// AIのNoteの印を除いたMarkdown
    case markdown(String)
    /// 1枚のページとして表示するHTML
    case html(String)

    /// 先頭の見出しとAIのNoteの印を除いた本文がHTMLの文書なら、全体を1枚のページとする。
    /// Markdownの途中にあるHTMLは、ページとして扱わない。
    public init(_ text: String) {
        let lines = TaskBody.lines(text)
        func next(from index: Int) -> Int { lines[index...].firstIndex { !$0.allSatisfy(\.isWhitespace) } ?? lines.count }
        var start = next(from: 0), body = lines
        if start < lines.count, lines[start].hasPrefix("# ") {
            start = next(from: start + 1)
            if start < lines.count, TaskBody.trimmingTrailingSpaces(lines[start]) == TaskNote.aiTag {
                body.remove(at: start)
                start = next(from: start + 1)
            }
        }
        let content = lines[start...].joined(separator: "\n")
        let isHTML = content.prefix(100).wholeMatch(of: /\s*(?:<!doctype\s+html|<html)(?:[\s>].*)?/.ignoresCase().dotMatchesNewlines()) != nil
        self = isHTML ? .html(content) : .markdown(body.joined(separator: "\n"))
    }
}

extension [TaskNote] {
    /// 前に読んだ並びの `index` にあったNoteが、いまどこにあるか。並べ替え、書き換え、題名の変更を追いかける。
    /// 削除されていれば `nil`。
    public func position(ofNoteAt index: Int, in old: [TaskNote]) -> Int? {
        let note = old[index]
        if indices.contains(index), self[index] == note { return index }
        if let exact = firstIndex(of: note) { return exact }
        // 変わっていないほかのNoteは、候補から外す。
        let candidates = indices.filter { !old.contains(self[$0]) }
        if let renamed = candidates.first(where: { self[$0].title == note.title && self[$0].isAIGenerated == note.isAIGenerated }) { return renamed }
        // 題名まで変わっていても、数が減らず、同じ場所に見慣れないNoteがあれば、それとみなす。
        return count >= old.count && candidates.contains(index) && self[index].isAIGenerated == note.isAIGenerated ? index : nil
    }
}
