import AppKit
import SwiftTerm
import ToddCore

/// hcで動くAIの端末を、画面につないだもの。
@MainActor
final class ChatTerminal: NSObject, @MainActor LocalProcessTerminalViewDelegate {
    let view: ChatTerminalView
    private let ended: () -> Void
    private let resized: (TerminalSize) -> Void
    private var isClosing = false

    init(
        executable: String, arguments: [String], environment: [String: String], folder: URL,
        openLink: @escaping (URL) -> Void, reference: @escaping (String) -> String?, typed: @escaping () -> Void,
        resized: @escaping (TerminalSize) -> Void, ended: @escaping () -> Void
    ) {
        // 枠に入る前につなぐので、行と桁が決まる大きさにしておく。
        view = ChatTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 320))
        self.ended = ended
        self.resized = resized
        super.init()
        view.openLink = openLink
        view.reference = reference
        view.typed = typed
        view.processDelegate = self
        view.startProcess(
            executable: executable, args: arguments,
            environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: folder.path
        )
    }

    /// 画面から切り離す。AIは止まらない。このあとの終了は知らせない。
    func close() {
        isClosing = true
        view.terminate()
        view.removeFromSuperview()
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) { resized(TerminalSize(cols: newCols, rows: newRows)) }
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        if !isClosing { ended() }
    }

    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        if !isClosing { ended() }
    }
}

final class ChatTerminalView: LocalProcessTerminalView {
    fileprivate var openLink: (URL) -> Void = { _ in }
    /// タイムライン項目のIDから、入力欄に書く文字列を作る。
    fileprivate var reference: (String) -> String? = { _ in nil }
    fileprivate var typed: () -> Void = {}
    var appearanceConfiguration = AppearanceConfiguration() { didSet { if appearanceConfiguration != oldValue { applyColors() } } }
    private let relay = TerminalRelay()

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        applyColors()
        relay.view = self
        registerForDraggedTypes([.toddTimeline])
        terminalDelegate = relay
        setAccessibilityLabel("チャット")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.string(forType: .toddTimeline) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let id = sender.draggingPasteboard.string(forType: .toddTimeline), let text = reference(id) else { return false }
        // 入力欄に書くだけで、送信はしない。
        send(txt: text + " ")
        window?.makeFirstResponder(self)
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// 端末は設定したときの色を使い続けるので、明るさの切り替えのたびに設定し直す。
    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            func fixed(_ color: NSColor) -> NSColor { color.usingColorSpace(.deviceRGB) ?? color }
            nativeForegroundColor = fixed(appearanceConfiguration.palette == nil ? .textColor : appearanceConfiguration.text)
            nativeBackgroundColor = fixed(appearanceConfiguration.background)
        }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        super.send(source: source, data: data)
        // 端末の自動応答もここを通るので、キー入力だけを数える。
        if NSApp?.currentEvent?.type == .keyDown { typed() }
    }

    /// 端末に出たリンクも、本文のリンクと同じ制限で開く。
    override func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        if let url = URL(string: request.link) { openLink(url) }
    }
}

/// 端末からの要求をそのまま端末のビューに渡し、クリップボードの読み書きだけを断る。
/// 端末に特定の文字列が表示されるだけで、中身がAIに渡ったり、貼り付ける内容をすり替えられたりするためである。
/// オーナーが端末の文字を選んでコピーする操作は、ここを通らない。
@MainActor
private final class TerminalRelay: @MainActor TerminalViewDelegate {
    weak var view: ChatTerminalView?

    func clipboardRead(source: TerminalView) -> Data? { nil }

    func clipboardCopy(source: TerminalView, content: Data) {}
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        view?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) { view?.setTerminalTitle(source: source, title: title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        view?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) { view?.send(source: source, data: data) }
    func scrolled(source: TerminalView, position: Double) { view?.scrolled(source: source, position: position) }
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        view?.requestOpenLink(source: source, request: request)
    }
    func bell(source: TerminalView, style: BellStyle) { view?.bell(source: source, style: style) }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        view?.rangeChanged(source: source, startY: startY, endY: endY)
    }
}
