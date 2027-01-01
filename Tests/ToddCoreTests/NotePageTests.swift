import Testing
@testable import ToddCore

@Suite struct NotePageTests {
    @Test("HTMLの文書だけを、1枚のページとして表示する", arguments: [
        "# 図\n#ai-generated\n\n<!DOCTYPE html>\n<p>a</p>",
        "# 図\n\n  <!doctype HTML>\n<p>a</p>",
        "<html lang=\"ja\"><p>a</p></html>",
        "\n<HTML>",
    ])
    func findsHTML(text: String) {
        guard case .html(let html) = NotePage(text) else { return #expect(Bool(false), "HTMLと判定されない") }
        #expect(!html.contains("# 図") && !html.contains(TaskNote.aiTag))
    }

    @Test("途中にHTMLがあっても、Markdownとして表示する", arguments: [
        "# 題名\n本文\n<!DOCTYPE html>", "<div>a</div>", "# 題名\n```html\n<html></html>\n```", "<htmlx>", "## 小見出し\n<html>", "", "# 題名",
    ])
    func keepsMarkdown(text: String) {
        #expect(NotePage(text) == .markdown(text))
    }

    @Test func hidesOnlyTheMarkOfAINotes() {
        #expect(NotePage("# Plan\n#ai-generated\n\n手順\n#ai-generated") == .markdown("# Plan\n\n手順\n#ai-generated"))
        #expect(NotePage("#ai-generated\n手順") == .markdown("#ai-generated\n手順"))
    }

    @Test func followsNotes() {
        let note = TaskNote("# Note"), a = TaskNote("# A\n1"), b = TaskNote("# B\n2")
        let old = [note, a, b]
        #expect([note, b, a].position(ofNoteAt: 1, in: old) == 2)
        #expect([note, TaskNote("# 追加"), TaskNote("# A\n書き換え"), b].position(ofNoteAt: 1, in: old) == 2)
        #expect([note, TaskNote("# 新しい題名\n1"), b].position(ofNoteAt: 1, in: old) == 1)
        #expect([note, b].position(ofNoteAt: 1, in: old) == nil)
        // 同じ題名のNoteが残っていても、取り違えない。
        let twin = TaskNote("# A\n別の内容")
        #expect([note, twin].position(ofNoteAt: 1, in: [note, a, twin]) == nil)
        // AIのNoteが、消えたオーナーのNoteの場所に入っても、取り違えない。
        #expect([note, TaskNote(aiTitle: "Plan", content: ""), b].position(ofNoteAt: 1, in: old) == nil)
    }
}
