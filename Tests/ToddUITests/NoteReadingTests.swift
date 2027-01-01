import AppKit
import SwiftUI
import Testing
@testable import ToddCore
@testable import ToddUI

@MainActor
@Suite(.serialized) struct NoteReadingTests {
    let scratch: Scratch
    let item: TaskItem
    let model: AppModel
    var editor: EditorController { model.editor }
    var note: NSTextView { editor.note.textView }

    init() async throws {
        scratch = try Scratch()
        item = try scratch.store.add(title: "タスク")
        try scratch.store.writeNote(item.id, title: "Plan", content: "手順1")
        try scratch.store.selectTask(item.id)
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults, chat: ChatController(tasks: scratch.store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] })
        )
        await model.start()
        let opened = await eventually { [model, item] in model.editor.document == .task(item.id) }
        #expect(opened)
    }

    private func text(of view: NoteDisplayView) async -> String {
        (try? await view.markdown?.evaluateJavaScript("note.innerText") as? String) ?? ""
    }

    private func shows(_ expected: String, in view: NoteDisplayView) async -> Bool {
        for _ in 0..<250 {
            if await text(of: view).contains(expected) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func remembersModeForEachNote() async throws {
        #expect(!editor.isReading)
        await editor.selectNote(1)
        #expect(editor.isReading)
        editor.toggleReading()
        #expect(!editor.isReading)
        await editor.selectNote(0)
        editor.toggleReading()
        #expect(editor.isReading)
        await editor.selectNote(1)
        #expect(!editor.isReading)
        // 題名を変えても、選んだ方を保つ。
        note.insertText("# 手順\n#ai-generated\n\n1", replacementRange: NSRange(location: 0, length: (note.string as NSString).length))
        await editor.flush()
        #expect(editor.notes[1].title == "手順" && !editor.isReading)
        await editor.open(.daily(LocalDate("2027-01-01")!))
        #expect(!editor.isReading)
        editor.toggleReading()
        #expect(editor.isReading)
        await editor.open(.task(item.id))
        #expect(editor.isReading)
    }

    /// 変換中の文字も、保存していない文字も、切り替えたときに失わず、表示にも出す。
    @Test func keepsUnsavedTextWhenSwitching() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: TaskDetailView(model: model, item: item).defaultAppStorage(scratch.defaults))
        window.orderFront(nil)
        #expect(await eventually { note.window === window })
        note.setSelectedRange(NSRange(location: (note.string as NSString).length, length: 0))
        note.insertText("\n入力", replacementRange: NSRange(location: NSNotFound, length: 0))
        note.setMarkedText("へんかん", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.toggleReading()
        #expect(await shows("入力へんかん", in: model.noteDisplay))
        #expect(note.window == nil)
        #expect(await eventually { (try? scratch.store.body(of: item.id).notes[0].text) == "# Note\n入力へんかん" })
        // AIなどが書き換えたら、表示にも出す。
        _ = try scratch.store.saveNote(item.id, "# Note\n別の内容", base: editor.notes[0], at: 0)
        #expect(await shows("別の内容", in: model.noteDisplay))
        editor.toggleReading()
        #expect(await eventually { note.window === window })
        #expect(note.string == "# Note\n別の内容" && !editor.isDirty)
    }

    @Test func followsNoteInItsOwnWindow() async throws {
        let windows = model.noteWindows
        await windows.open(.task(item.id), index: 1, from: nil)
        let opened = try #require(windows.windows.first)
        defer { for note in windows.windows { note.window.close() } }
        #expect(opened.window.title == "Plan — タスク" && !opened.window.isRestorable)
        #expect(await shows("手順1", in: opened.display))
        // 同じNoteは、同じウィンドウで開く。
        await windows.open(.task(item.id), index: 1, from: nil)
        #expect(windows.windows.count == 1)
        await windows.open(.task(item.id), index: 0, from: nil)
        #expect(windows.windows.count == 2)

        _ = try scratch.store.addNote(item.id)
        try scratch.store.moveNote(item.id, try scratch.store.body(of: item.id).notes[1], from: 1, to: 2)
        try scratch.store.writeNote(item.id, title: "Plan", content: "手順2")
        #expect(await shows("手順2", in: opened.display))

        opened.zoom(by: 2)
        #expect(abs(try #require(opened.display.markdown).pageZoom - 1.15 * 1.15) < 0.001)
        opened.display.resetZoom()
        #expect(opened.display.markdown?.pageZoom == 1)

        let notes = try scratch.store.body(of: item.id).completeNotes, index = try #require(notes.firstIndex { $0.title == "Plan" })
        try scratch.store.deleteNote(item.id, notes[index], at: index)
        #expect(await eventually { opened.state == .missing("このNoteは削除されました") })
        try scratch.store.delete(item.id)
        #expect(await eventually { windows.windows[1].state == .missing("このタスクは削除されました") })
    }

    @Test func closesNoteWindowsWithMainWindow() async throws {
        let main = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        main.isReleasedWhenClosed = false
        await model.noteWindows.open(.daily(LocalDate("2027-01-01")!), index: 0, from: main)
        #expect(model.noteWindows.windows.map(\.window.title) == ["Daily Note 2027-01-01"])
        main.close()
        #expect(model.noteWindows.windows.isEmpty)
    }
}
