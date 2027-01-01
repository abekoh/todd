import AppKit
import SwiftUI
import ToddCore
import WebKit

/// NoteかDaily Noteを、MarkdownかHTMLのページとして見せる。
///
/// Markdownのページは使い回す。HTMLのページは、Noteを切り替えるか、画面から外れるたびに捨て、JavaScriptを止める。
final class NoteDisplayView: NSView {
    struct Content: Equatable {
        /// 別のNoteに切り替わったかを見分ける。同じなら、読んでいた位置を保つ。
        let id: String
        let page: NotePage
        let colors: NoteColors
    }

    /// 倍率。1が標準。
    var zoom = 1.0 { didSet { applyZoom() } }
    /// ピンチで拡大できるようにする。
    var allowsPinch = false
    private(set) var markdown: MarkdownWebView?
    private(set) var html: HTMLWebView?
    private let message = NSTextField(wrappingLabelWithString: "")

    private let paths: ToddPaths
    private let openLink: (URL) -> Void
    private let openExternalLink: (URL) -> Void
    private var content: Content?
    private var shown: Content?
    private var updating: Task<Void, Never>?

    /// `openLink` はMarkdownのリンクを、`openExternalLink` はHTMLの中の、確認を済ませたリンクを開く。
    init(paths: ToddPaths, openLink: @escaping (URL) -> Void, openExternalLink: @escaping (URL) -> Void) {
        self.paths = paths
        self.openLink = openLink
        self.openExternalLink = openExternalLink
        super.init(frame: .zero)
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false
        addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: centerXAnchor), message.centerYAnchor.constraint(equalTo: centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    func show(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        update()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { discardHTML() } else { update() }
    }

    /// 重なった要求はまとめ、最後に渡された内容を必ず表示する。
    private func update() {
        guard updating == nil, window != nil else { return }
        updating = Task {
            while let content, content != shown, window != nil {
                shown = content
                do {
                    try await display(content)
                    message.isHidden = true
                } catch is CancellationError {
                    continue
                } catch {
                    // 読み込みの途中で次の内容に替わったときは、次の結果を待つ。
                    if content == self.content { show(error) }
                }
            }
            updating = nil
        }
    }

    private func display(_ content: Content) async throws {
        switch content.page {
        case .markdown(let text):
            discardHTML()
            shown = content
            if markdown == nil {
                let view = try await MarkdownWebView(paths: paths, openLink: openLink)
                view.stopped = { [weak self] in self?.restartMarkdown() }
                markdown = view
                add(view)
            }
            try await markdown?.show(text, id: content.id, colors: content.colors)
            markdown?.isHidden = false
        case .html(let source):
            markdown?.isHidden = true
            if html?.identifier?.rawValue != content.id {
                discardHTML()
                shown = content
                let view = try await HTMLWebView(openLink: openExternalLink)
                view.identifier = .init(content.id)
                // 動かしたJavaScriptが原因かもしれないので、自動ではやり直さない。
                view.stopped = { [weak self, weak view] in
                    guard let self, let view, view === html else { return }
                    discardHTML()
                    shown = self.content
                    show(ToddError(.failed, "ページの表示が止まりました。編集に切り替えて戻すと、もう一度表示します。"))
                }
                html = view
                add(view)
            } else if html?.source == source {
                return
            }
            try await html?.show(source)
        }
    }

    private func add(_ view: NoteWebView) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        applyZoom()
    }

    private func discardHTML() {
        guard let html else { return }
        html.cancelLoading()
        html.removeFromSuperview()
        self.html = nil
        shown = nil
    }

    private func restartMarkdown() {
        markdown?.removeFromSuperview()
        markdown = nil
        shown = nil
        update()
    }

    private func show(_ error: any Error) {
        markdown?.isHidden = true
        message.stringValue = (error as? ToddError)?.message ?? error.localizedDescription
        message.isHidden = false
    }

    private func applyZoom() {
        for view in [markdown, html].compacted() {
            view.allowsMagnification = allowsPinch
            view.pageZoom = zoom
        }
    }

    /// ピンチの拡大も含めて、標準の大きさに戻す。
    func resetZoom() {
        zoom = 1
        for view in [markdown, html].compacted() { view.magnification = 1 }
    }
}

extension [NoteWebView?] {
    fileprivate func compacted() -> [NoteWebView] { compactMap(\.self) }
}

/// 画面に置いた `NoteDisplayView` に、内容と配色を渡す。
struct NoteReader: NSViewRepresentable {
    let view: NoteDisplayView
    let id: String
    let text: String
    let appearance: AppearanceConfiguration
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> NoteDisplayView { view }

    func updateNSView(_ view: NoteDisplayView, context: Context) {
        view.show(.init(id: id, page: NotePage(text), colors: NoteColors(appearance, isDark: colorScheme == .dark)))
    }
}
