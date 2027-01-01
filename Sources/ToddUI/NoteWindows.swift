import AppKit
import Observation
import SwiftUI
import ToddCore

/// NoteかDaily Noteを1つ、大きく表示するウィンドウ。編集はできない。
///
/// 編集欄は1度に1つの文書しか扱わないので、内容は保存されたファイルから自分で読む。
@MainActor
@Observable
final class NoteWindow: NSObject, NSWindowDelegate {
    enum State: Equatable {
        case shown(String)
        case missing(String)
    }

    let document: EditorDocument
    private(set) var state: State
    @ObservationIgnored let display: NoteDisplayView
    @ObservationIgnored let window: NSWindow
    @ObservationIgnored fileprivate var focusChanged: (NoteWindow, Bool) -> Void = { _, _ in }
    @ObservationIgnored fileprivate var closed: (NoteWindow) -> Void = { _ in }
    /// 最後に読んだNoteの並びと、その中での位置。Daily Noteでは使わない。
    @ObservationIgnored private var notes: [TaskNote] = []
    @ObservationIgnored fileprivate private(set) var index: Int

    fileprivate init(_ document: EditorDocument, index: Int, model: AppModel, showMain: @escaping () -> Void) {
        (self.document, self.index) = (document, index)
        state = .shown("")
        display = model.makeNoteDisplay(showMain: showMain)
        display.allowsPinch = true
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        super.init()
        window.isReleasedWhenClosed = false
        // 次に起動したときは開かない。
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentMinSize = NSSize(width: 320, height: 240)
        window.contentView = NSHostingView(rootView: NoteWindowView(model: model, note: self))
        window.setContentSize(NSSize(width: 920, height: 760))
    }

    /// 保存された内容を読み直す。並べ替えや題名の変更があっても、同じNoteを追いかける。
    fileprivate func reload(_ service: TaskService, title: String?) async {
        let text: String, name: String
        do {
            switch document {
            case .daily(let date):
                (text, name) = (try await service.perform { try $0.dailyNote(date) }, "Daily Note \(date)")
            case .task(let id):
                let current = try await service.perform { try $0.body(of: id) }.completeNotes
                if !notes.isEmpty {
                    guard let position = current.position(ofNoteAt: index, in: notes) else { return lose("このNoteは削除されました") }
                    index = position
                }
                index = min(index, current.count - 1)
                notes = current
                (text, name) = (current[index].text, [current[index].title ?? "無題", title].compactMap(\.self).joined(separator: " — "))
            }
        } catch let error as ToddError where error.code == .notFound {
            return lose("このタスクは削除されました")
        } catch {
            // 同期の途中などで読めないだけなら、前の内容を残し、次の変更で読み直す。
            return
        }
        if window.title != name { window.title = name }
        if state != .shown(text) { state = .shown(text) }
    }

    fileprivate var isMissing: Bool { if case .missing = state { true } else { false } }

    private func lose(_ message: String) { if state != .missing(message) { state = .missing(message) } }

    func zoom(by steps: Int) { display.zoom = min(max(display.zoom * pow(1.15, Double(steps)), 0.5), 4) }

    func windowDidBecomeKey(_ notification: Notification) { focusChanged(self, true) }
    func windowDidResignKey(_ notification: Notification) { focusChanged(self, false) }
    func windowWillClose(_ notification: Notification) { closed(self) }
}

private struct NoteWindowView: View {
    let model: AppModel
    let note: NoteWindow

    var body: some View {
        Group {
            switch note.state {
            case .shown(let text): NoteReader(view: note.display, id: "window", text: text, appearance: model.appearance)
            case .missing(let message): ContentUnavailableView(message, systemImage: "doc.questionmark")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: model.appearance.background))
    }
}

/// 開いているNoteのウィンドウ
@MainActor
@Observable
final class NoteWindows {
    /// 操作を受けているウィンドウ。メインのウィンドウを使っていれば `nil`。
    private(set) var front: NoteWindow?
    @ObservationIgnored private(set) var windows: [NoteWindow] = []
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private weak var main: NSWindow?
    @ObservationIgnored private var mainClosing: (any NSObjectProtocol)?

    init(model: AppModel) { self.model = model }

    /// すでに開いていれば、そのウィンドウを前に出す。
    func open(_ document: EditorDocument, index: Int, from main: NSWindow?) async {
        await reload()
        if let existing = windows.first(where: { $0.document == document && $0.index == index && !$0.isMissing }) {
            return existing.window.makeKeyAndOrderFront(nil)
        }
        let note = NoteWindow(document, index: index, model: model) { [weak self] in self?.main?.makeKeyAndOrderFront(nil) }
        note.focusChanged = { [weak self] note, isFront in
            guard let self else { return }
            if isFront { front = note } else if front === note { front = nil }
        }
        note.closed = { [weak self] note in
            guard let self else { return }
            windows.removeAll { $0 === note }
            if front === note { front = nil }
        }
        await note.reload(model.service, title: title(of: document))
        if let last = windows.last?.window {
            note.window.setFrameTopLeftPoint(last.cascadeTopLeft(from: NSPoint(x: last.frame.minX, y: last.frame.maxY)))
        } else {
            note.window.center()
        }
        windows.append(note)
        note.window.makeKeyAndOrderFront(nil)
        closeTogether(with: main)
    }

    func reload() async {
        for note in windows { await note.reload(model.service, title: title(of: note.document)) }
    }

    private func title(of document: EditorDocument) -> String? {
        if case .task(let id) = document { model.snapshot?[id]?.title } else { nil }
    }

    /// メインのウィンドウを閉じたら一緒に閉じ、これまでどおりアプリが終わるようにする。
    private func closeTogether(with main: NSWindow?) {
        guard mainClosing == nil, let main else { return }
        self.main = main
        mainClosing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: main, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for note in self.windows { note.window.close() }
                self.mainClosing.map(NotificationCenter.default.removeObserver)
                self.mainClosing = nil
            }
        }
    }
}

extension AppModel {
    /// 開いているNoteかDaily Noteを、別のウィンドウに表示する。保存した内容を読むので、先に保存する。
    func openNoteWindow() {
        let main = NSApp?.mainWindow
        Task {
            await editor.flush()
            guard let document = editor.document else { return }
            await noteWindows.open(document, index: editor.noteIndex, from: main)
        }
    }
}
