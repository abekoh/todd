import AppKit
import Testing
@testable import ToddCore
@testable import ToddUI

@MainActor
@Suite struct EditorTests {
    let scratch: Scratch
    let item: TaskItem
    let editor: EditorController
    var note: NSTextView { editor.note.textView }
    func pane(_ section: FixedSection) -> TextPane { editor.sections[section]! }
    func end(_ view: NSTextView) -> NSRange { NSRange(location: (view.string as NSString).length, length: 0) }

    init() async throws {
        scratch = try Scratch()
        item = try scratch.store.add(title: "タスク")
        editor = EditorController(service: TaskService(store: scratch.store), saveDelay: .milliseconds(50))
        editor.note.scrollView?.frame = NSRect(x: 0, y: 0, width: 500, height: 500)
        await editor.open(.task(item.id))
    }

    func body() throws -> TaskBody { try scratch.store.body(of: item.id) }

    @Test func savesEachFieldAutomatically() async throws {
        #expect(note.string == "# Note")
        note.insertText("\n\nNote", replacementRange: end(note))
        pane(.goal).textView.insertText("1行\nだけ", replacementRange: NSRange(location: 0, length: 0))
        #expect(editor.isDirty)
        #expect(await eventually { try! body().notes[0].text == "# Note\n\nNote" && body().section(.goal) == "1行 だけ" })
        #expect(await eventually { !editor.isDirty })
        #expect(!pane(.goal).isEmpty && pane(.context).isEmpty)
    }

    @Test func openingWithoutEditingDoesNotTouchTheFile() async throws {
        let url = scratch.store.paths.taskFile(item.id)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        await editor.flush()
        await editor.selectNote(0)
        await editor.open(nil)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == before)
    }

    /// 編集している間にAIが別の項目を更新しても、両方が残る。
    @Test func keepsChangesMadeElsewhereWhileEditing() async throws {
        note.setSelectedRange(end(note))
        note.insertText("\n自分のNote", replacementRange: NSRange(location: NSNotFound, length: 0))
        try scratch.store.setSection(item.id, .status, to: "AIが更新")
        try scratch.store.writeNote(item.id, title: "Plan", content: "手順")
        await editor.reloadIfChanged()
        // 編集していない欄には、すぐに反映する。
        #expect(pane(.status).text == "AIが更新" && editor.notes.map(\.title) == ["Note", "Plan"])
        #expect(note.string == "# Note\n自分のNote" && note.selectedRange() == end(note))
        await editor.flush()
        #expect(try body().section(.status) == "AIが更新")
        #expect(try body().notes.map(\.title) == ["Note", "Plan"] && body().notes[0].text == "# Note\n自分のNote")
    }

    @Test func doesNotSaveWhileComposing() async throws {
        note.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: end(note))
        #expect(note.hasMarkedText())
        try await Task.sleep(for: .milliseconds(150))
        try scratch.store.setSection(item.id, .goal, to: "外部の変更")
        await editor.reloadIfChanged()
        #expect(note.hasMarkedText() && pane(.goal).text == "外部の変更")
        #expect(try body().notes == [.first])
        note.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        await editor.flush()
        #expect(try body().notes[0].text == "# Note日本")
    }

    @Test func managesNoteTabs() async throws {
        note.insertText("\n残す", replacementRange: end(note))
        await editor.addNote()
        #expect(editor.noteIndex == 1 && note.string == "# Note 2")
        #expect(try body().notes[0].text == "# Note\n残す")
        // 「---」を書くと分かれ、書いていた方を開いたままにする。
        note.insertText("\n\n---\n# 次\n続き", replacementRange: end(note))
        await editor.flush()
        #expect(editor.notes.map(\.title) == ["Note", "Note 2", "次"] && editor.noteIndex == 2 && note.string == "# 次\n続き")
        await editor.moveNote(2, to: 1)
        #expect(editor.notes.map(\.title) == ["Note", "次", "Note 2"] && editor.noteIndex == 1)
        // 開いているNoteは、ほかで増減しても追いかける。
        try scratch.store.deleteNote(item.id, editor.notes[2], at: 2)
        await editor.reloadIfChanged()
        note.insertText("き", replacementRange: end(note))
        await editor.deleteNote(1)
        #expect(editor.notes == [TaskNote("# Note\n残す")] && editor.noteIndex == 0 && note.string == "# Note\n残す")
    }

    @Test func showsWhyAFieldCannotBeSaved() async throws {
        var reported = 0
        editor.reportError = { _ in reported += 1 }
        let context = pane(.context)
        context.textView.insertText("---", replacementRange: NSRange(location: 0, length: 0))
        await editor.flush()
        #expect(context.error != nil && context.text == "---" && reported == 0)
        context.textView.insertText("***", replacementRange: NSRange(location: 0, length: 3))
        await editor.flush()
        #expect(try context.error == nil && body().section(.context) == "***")
    }

    @Test func frontmatterIsSavedWhenTheFieldLosesFocus() async throws {
        let view = editor.frontmatter.textView
        #expect(view.string == (try scratch.store.content(of: item.id).frontmatter))
        // 焦点のない欄に文字を入れると、AppKitはその場で編集の終わりを知らせる。実際の画面と同じく、焦点を移して確かめる。
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        window.contentView?.addSubview(try #require(editor.note.scrollView))
        defer { window.close() }
        #expect(window.makeFirstResponder(view))
        view.insertText("later", replacementRange: (view.string as NSString).range(of: "draft"))
        try await Task.sleep(for: .milliseconds(150))
        #expect(try scratch.store.snapshot()[item.id]?.group == "draft")
        // 次の欄の自動保存は、frontmatterの保存に取り消されない。
        #expect(window.makeFirstResponder(note))
        note.insertText("x", replacementRange: end(note))
        #expect(await eventually { try! body().notes[0].text == "# Notex" })
        #expect(await eventually { try! scratch.store.snapshot()[item.id]?.group == "later" })
        #expect(await eventually { editor.logs.last?.detail == "Laterに移した" })

        view.insertText("id: x\n", replacementRange: NSRange(location: 0, length: 0))
        await editor.flush()
        #expect(editor.frontmatter.error != nil)
        editor.revertFrontmatter()
        #expect(!view.string.hasPrefix("id: x") && editor.frontmatter.error == nil)
    }

    @Test func fieldsGrowWithTheirContent() {
        let context = pane(.context), small = context.height(width: 300)
        context.textView.insertText(String(repeating: "長い文章", count: 60), replacementRange: NSRange(location: 0, length: 0))
        let narrow = context.height(width: 300)
        #expect(small >= 26 && narrow > small * 3 && context.height(width: 600) < narrow)
    }

    @Test func undoWorksWithinADocument() async throws {
        note.insertText("取り消す", replacementRange: end(note))
        let undo = try #require(note.undoManager)
        #expect(undo.canUndo)
        undo.undo()
        #expect(note.string == "# Note")
        note.insertText("別", replacementRange: end(note))
        await editor.open(nil)
        #expect(!undo.canUndo)
    }

    @Test func rescuesTextWhenTheTaskIsGone() async throws {
        var message = ""
        editor.reportError = { message = ($0 as? ToddError)?.message ?? "" }
        note.insertText("消えては困る", replacementRange: end(note))
        try scratch.store.delete(item.id)
        await editor.open(nil)
        let path = try #require(message.split(separator: "\n").last)
        #expect(try String(contentsOfFile: String(path), encoding: .utf8).contains("消えては困る"))
    }

    @Test func linksShowCurrentTitlesAndOpen() async throws {
        let target = try scratch.store.add(title: "新しい題")
        try scratch.store.setSection(item.id, .context, to: "[[\(target.id)|古い題]] を参照")
        editor.titleOfTask = { $0 == target.id ? "新しい題" : nil }
        var opened: String?
        editor.openTask = { opened = $0 }
        await editor.reloadIfChanged()
        let view = pane(.context).textView
        #expect(view.string.contains("|新しい題]]"))
        #expect(!editor.isDirty)

        let label = (view.string as NSString).range(of: "新しい題")
        let link = try #require(view.textStorage?.attribute(.link, at: label.location, effectiveRange: nil))
        #expect(pane(.context).textView(view, clickedOnLink: link, at: label.location))
        #expect(opened == target.id)
        // 見えないIDの中には、カーソルを置けない。
        view.setSelectedRange(NSRange(location: label.location - 10, length: 0))
        #expect(view.selectedRange().location == label.location || view.selectedRange().location == label.location - 39)
    }

    @Test func headingsFoldTogether() {
        let closed = SectionFolding.toggledAll(SectionFolding.standard)
        #expect(FixedSection.allCases.allSatisfy { SectionFolding.contains(closed, $0.rawValue) })
        #expect(SectionFolding.toggledAll(closed) == SectionFolding.standard)
        #expect(SectionFolding.toggled(SectionFolding.standard, "Frontmatter") == "")
    }
}
