import AppKit
import Testing
@testable import ToddCore
@testable import ToddUI

@MainActor
@Suite struct EditorTests {
    let scratch: Scratch
    let item: TaskItem
    let editor: EditorController
    var view: NSTextView { editor.textView }
    var end: NSRange { NSRange(location: (view.string as NSString).length, length: 0) }

    init() async throws {
        scratch = try Scratch()
        item = try scratch.store.add(title: "タスク")
        editor = EditorController(service: TaskService(store: scratch.store), defaults: scratch.defaults, saveDelay: .milliseconds(50))
        editor.scrollView.frame = NSRect(x: 0, y: 0, width: 500, height: 500)
        await editor.open(.task(item.id))
    }

    func body() throws -> TaskBody { try scratch.store.body(of: item.id) }

    @Test func savesAutomatically() async throws {
        view.insertText("メモ", replacementRange: end)
        #expect(editor.isDirty)
        #expect(await eventually { try! body().memo == "メモ" })
        #expect(!editor.isDirty)
    }

    @Test func openingWithoutEditingDoesNotTouchTheFile() async throws {
        let url = scratch.store.paths.taskFile(item.id)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        await editor.flush()
        await editor.open(nil)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == before)
    }

    /// 編集している間にAIが別の項目を更新しても、両方が残る。
    @Test func keepsChangesMadeElsewhereWhileEditing() async throws {
        view.setSelectedRange(end)
        view.insertText("自分のメモ", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.selectedRange() == end)
        try scratch.store.setSection(item.id, .situation, to: "AIが更新")
        await editor.reloadIfChanged()
        #expect(!view.string.contains("AIが更新"))
        await editor.flush()
        #expect(try body().section(.situation) == "AIが更新")
        #expect(try body().memo == "自分のメモ")
        #expect(view.string == (try body().text))
        // カーソルは、書いていた位置に残る。
        #expect((view.string as NSString).substring(to: view.selectedRange().location).hasSuffix("自分のメモ"))
    }

    @Test func doesNotSaveWhileComposing() async throws {
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: end)
        #expect(view.hasMarkedText())
        try await Task.sleep(for: .milliseconds(150))
        try scratch.store.setSection(item.id, .goal, to: "外部の変更")
        await editor.reloadIfChanged()
        #expect(view.hasMarkedText())
        #expect(try body().memo == "")
        view.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        await editor.flush()
        #expect(try body().memo == "日本")
        #expect(try body().section(.goal) == "外部の変更")
    }

    @Test func foldingHidesAndProtectsFixedItems() async throws {
        let layout = try #require(view.textLayoutManager)
        func height() -> CGFloat {
            layout.ensureLayout(for: layout.documentRange)
            return layout.usageBoundsForTextContainer.height
        }
        let text = view.string
        #expect(editor.canFold)
        let open = height()
        editor.isFolded = true
        #expect(height() < open / 2)
        #expect(view.selectedRange().location == editor.foldedLength)
        view.setSelectedRange(NSRange(location: 0, length: (text as NSString).length))
        #expect(view.selectedRange().location == editor.foldedLength)
        view.setSelectedRange(NSRange(location: editor.foldedLength, length: 0))
        view.deleteBackward(nil)
        #expect(view.string == text)
        view.insertText("メモ", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.isFolded = false
        #expect(height() >= open)
        await editor.flush()
        #expect(try body().memo == "メモ")
        #expect(try body().section(.log) == "")
    }

    @Test func undoWorksWithinADocument() async throws {
        let text = view.string
        view.insertText("取り消す", replacementRange: end)
        let undo = try #require(view.undoManager)
        #expect(undo.canUndo)
        undo.undo()
        #expect(view.string == text)
        view.insertText("別", replacementRange: end)
        await editor.open(nil)
        #expect(!undo.canUndo)
    }

    @Test func rescuesTextWhenTheTaskIsGone() async throws {
        var message = ""
        editor.reportError = { message = ($0 as? ToddError)?.message ?? "" }
        view.insertText("消えては困る", replacementRange: end)
        try scratch.store.delete(item.id)
        await editor.open(nil)
        let path = try #require(message.split(separator: "\n").last)
        #expect(try String(contentsOfFile: String(path), encoding: .utf8).contains("消えては困る"))
    }

    @Test func linksShowCurrentTitlesAndOpen() async throws {
        let target = try scratch.store.add(title: "新しい題")
        try scratch.store.setSection(item.id, .background, to: "[[\(target.id)|古い題]] を参照")
        editor.titleOfTask = { $0 == target.id ? "新しい題" : nil }
        var opened: String?
        editor.openTask = { opened = $0 }
        await editor.reloadIfChanged()
        #expect(view.string.contains("|新しい題]]"))
        #expect(!editor.isDirty)

        let label = (view.string as NSString).range(of: "新しい題")
        let link = try #require(view.textStorage?.attribute(.link, at: label.location, effectiveRange: nil))
        #expect(editor.textView(view, clickedOnLink: link, at: label.location))
        #expect(opened == target.id)
        // 見えないIDの中には、カーソルを置けない。
        view.setSelectedRange(NSRange(location: label.location - 10, length: 0))
        #expect(view.selectedRange().location == label.location || view.selectedRange().location == label.location - 39)
    }
}
