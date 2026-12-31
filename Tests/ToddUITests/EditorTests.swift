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

    func file(_ name: String) throws -> URL {
        let url = scratch.root.appending(path: "source/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 座標から文字の位置を求められるように、ウィンドウに載せる。
    func show(_ pane: TextPane) throws -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = try #require(pane.scrollView)
        scroll.frame = NSRect(x: 0, y: 0, width: 500, height: 500)
        window.contentView?.addSubview(scroll)
        scroll.layoutSubtreeIfNeeded()
        return window
    }

    @Test func droppedFilesBecomeLinks() async throws {
        let window = try show(editor.note)
        defer { window.close() }
        let view = editor.note.textView
        note.insertText("\n前後", replacementRange: end(note))
        #expect(view.acceptableDragTypes.contains(.fileURL) && !pane(.context).textView.acceptableDragTypes.contains(.fileURL))
        let drag = try FakeDrag(files: [file("a b.txt"), file("c.txt")], at: view.point(before: "後"), in: view)
        #expect(view.draggingEntered(drag) == .copy && view.draggingUpdated(drag) == .copy)
        #expect(view.prepareForDragOperation(drag) && view.performDragOperation(drag))
        let links = "[a b.txt](../attachments/\(item.id)/a%20b.txt)\n[c.txt](../attachments/\(item.id)/c.txt)"
        #expect(await eventually { note.string == "# Note\n前\(links)後" })
        #expect(await eventually { try! body().notes[0].text == "# Note\n前\(links)後" })
        note.undoManager?.undo()
        #expect(note.string == "# Note\n前後")
    }

    /// ウィンドウに載る前に編集できるようになった欄も、ファイルのドロップを受け付ける。文書を閉じて編集できなくなったら、ファイルは断る。
    @Test func fileDropsAreRegisteredInAWindow() async throws {
        let window = try show(editor.note)
        defer { window.close() }
        window.orderFront(nil)
        let view = editor.note.textView
        #expect(view.registeredDraggedTypes.contains(.fileURL))
        let drag = try FakeDrag(files: [file("a.txt")], at: .zero, in: view)
        await editor.open(nil)
        #expect(view.draggingEntered(drag) == [])
    }

    @Test func foldersAreRefusedWithAReason() async throws {
        var message = ""
        editor.reportError = { message = ($0 as? ToddError)?.message ?? "" }
        let drag = FakeDrag(files: [scratch.root], at: .zero, in: editor.note.textView)
        #expect(editor.note.textView.performDragOperation(drag))
        #expect(await eventually { message.contains("フォルダは添付できません") })
        #expect(note.string == "# Note")
    }

    /// タイムライン項目は、ファイルとして扱わず、文字のリンクとして入れる。
    @Test(arguments: ["[件名](https://example.com)", "[[00000000-0000-7000-8000-000000000001|調査]]"])
    func timelineEntriesAreStillInsertedAsText(link: String) throws {
        let window = try show(editor.note)
        defer { window.close() }
        let view = editor.note.textView, drag = FakeDrag(files: [], at: view.point(before: "Note"), in: view)
        drag.draggingPasteboard.setString("id", forType: .toddTimeline)
        drag.draggingPasteboard.setString(link, forType: .string)
        var attached = false
        view.attach = { _ in attached = true }
        #expect(view.draggingEntered(drag) != [])
        #expect(view.prepareForDragOperation(drag) && view.performDragOperation(drag))
        #expect(note.string.contains(link) && !attached)
    }

    @Test func pastedImagesAreAttachedToTheDailyNote() async throws {
        let date = LocalDate("2026-12-12")!, view = editor.daily.textView
        await editor.open(.daily(date))
        view.pasteboard = NSPasteboard.withUniqueName()
        defer { view.pasteboard.releaseGlobally() }
        let menu = NSMenuItem(title: "", action: #selector(NSText.paste(_:)), keyEquivalent: "")
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.pasteboard.setData(bitmap.tiffRepresentation, forType: .tiff)
        #expect(view.validateUserInterfaceItem(menu))
        view.paste(nil)
        #expect(await eventually { view.string.wholeMatch(of: /\[image-\d{8}-\d{6}\.png\]\(\.\.\/attachments\/2026-12-12\/image-\d{8}-\d{6}\.png\)/) != nil })
        let folder = scratch.store.paths.attachments.appending(path: "2026-12-12")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first)
        #expect(try Data(contentsOf: folder.appending(path: name)).starts(with: [0x89, 0x50, 0x4E, 0x47]))
        await editor.flush()
        #expect(try scratch.store.dailyNote(date) == view.string)
    }

    @Test func attachmentIsCanceledWhenAnotherDocumentOpens() async throws {
        let other = try scratch.store.add(title: "別")
        var message = ""
        editor.reportError = { message = ($0 as? ToddError)?.message ?? "" }
        let file = try file("a.txt")
        async let opening: Void = editor.open(.task(other.id))
        #expect(editor.note.textView.performDragOperation(FakeDrag(files: [file], at: .zero, in: editor.note.textView)))
        await opening
        #expect(await eventually { !message.isEmpty || note.string != "# Note" })
        // 切り替えの前に入ったか、取り消されたかのどちらかで、別のタスクには入らない。
        #expect(note.string == "# Note" && !message.isEmpty)
        #expect(try body().notes[0].text == "# Note" && scratch.store.body(of: other.id).notes == [.first])
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.store.paths.attachments.appending(path: item.id).path).isEmpty)
    }

    @Test func attachmentLinksOpen() async throws {
        let file = try file("図 1.txt"), added = try scratch.store.attach([file], to: .task(item.id))[0]
        var opened: String?
        editor.openAttachment = { opened = $0 }
        note.insertText("\n\(added.link) [相対](../tasks/x.md)", replacementRange: end(note))
        let text = note.string as NSString
        let link = try #require(note.textStorage?.attribute(.link, at: text.range(of: "図 1").location, effectiveRange: nil))
        #expect(note.textStorage?.attribute(.link, at: text.range(of: "相対").location, effectiveRange: nil) == nil)
        #expect(editor.note.textView(note, clickedOnLink: link, at: 0))
        #expect(try scratch.store.paths.attachment(at: #require(opened)).lastPathComponent == added.name)
    }

    @Test func headingsFoldTogether() {
        let closed = SectionFolding.toggledAll(SectionFolding.standard)
        #expect(FixedSection.allCases.allSatisfy { SectionFolding.contains(closed, $0.rawValue) })
        #expect(SectionFolding.toggledAll(closed) == SectionFolding.standard)
        #expect(SectionFolding.toggled(SectionFolding.standard, "Frontmatter") == "")
    }
}

extension NSTextView {
    /// 指定した文字の手前にあたる位置
    func point(before text: String) -> NSPoint {
        let range = (string as NSString).range(of: text, options: .backwards)
        textLayoutManager?.ensureLayout(for: textLayoutManager!.documentRange)
        let rect = firstRect(forCharacterRange: range, actualRange: nil)
        return convert(window!.convertPoint(fromScreen: NSPoint(x: rect.minX, y: rect.midY)), from: nil)
    }
}

@MainActor
final class FakeDrag: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingLocation: NSPoint
    weak var draggingDestinationWindow: NSWindow?

    init(files: [URL], at point: NSPoint, in view: NSView) {
        draggingLocation = view.convert(point, to: nil)
        draggingDestinationWindow = view.window
        super.init()
        if !files.isEmpty { draggingPasteboard.writeObjects(files as [NSURL]) }
    }

    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
