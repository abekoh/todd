import AppKit
import SwiftTerm
import ToddCore

/// 1つのタブで動くAIと、その端末の表示。
@MainActor
final class ChatTerminal: NSObject, @MainActor LocalProcessTerminalViewDelegate {
    let view: ChatTerminalView
    private let ended: (Int32?) -> Void
    private var isClosing = false

    init(
        executable: String, arguments: [String], environment: [String: String], folder: URL,
        openLink: @escaping (URL) -> Void, typed: @escaping () -> Void, ended: @escaping (Int32?) -> Void
    ) {
        // 表示する前に起動するタブもあるので、行と桁が決まる大きさにしておく。
        view = ChatTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 320))
        self.ended = ended
        super.init()
        view.openLink = openLink
        view.typed = typed
        view.processDelegate = self
        view.startProcess(
            executable: executable, args: arguments,
            environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: folder.path
        )
    }

    /// 端末を止める。このあとの終了は知らせない。
    func close() {
        isClosing = true
        view.terminate()
        view.removeFromSuperview()
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        if !isClosing { ended(exitCode) }
    }

    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        if !isClosing { ended(nil) }
    }
}

final class ChatTerminalView: LocalProcessTerminalView {
    fileprivate var openLink: (URL) -> Void = { _ in }
    fileprivate var typed: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        applyColors()
        setAccessibilityLabel("チャット")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// 端末は設定したときの色を使い続けるので、明るさの切り替えのたびに設定し直す。
    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            func fixed(_ color: NSColor) -> NSColor { color.usingColorSpace(.deviceRGB) ?? color }
            nativeForegroundColor = fixed(.textColor)
            nativeBackgroundColor = fixed(.textBackgroundColor)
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
