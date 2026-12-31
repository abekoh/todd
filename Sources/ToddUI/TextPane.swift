import AppKit
import Observation
import ToddCore

/// タイムライン項目を落とされたら、文字を入れる代わりに知らせる編集欄。
final class PaneTextView: NSTextView {
    var dropEntry: ((String) -> Void)?

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let dropEntry, let id = sender.draggingPasteboard.string(forType: .toddTimeline) else { return super.performDragOperation(sender) }
        dropEntry(id)
        return true
    }
}

/// 編集欄の1つ。文字の装飾とリンクを受け持ち、保存は `EditorController` に任せる。
@MainActor
@Observable
final class TextPane: NSObject {
    enum Kind: Equatable {
        case section(FixedSection)
        case frontmatter
        case note
        case daily
    }

    @ObservationIgnored let kind: Kind
    @ObservationIgnored let textView: PaneTextView
    /// 残りの高さいっぱいに広げ、中だけを動かす欄。固定項目では `nil` にし、内容に合わせて高さを変える。
    @ObservationIgnored let scrollView: NSScrollView?
    private(set) var isEmpty = true
    /// 高さを測り直すための番号
    private(set) var revision = 0
    /// 保存できない理由。直すまで、入力した内容は欄に残す。
    var error: String?

    /// 最後に読み書きした、ファイルの内容
    @ObservationIgnored var source = ""
    @ObservationIgnored var isDirty = false
    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored var ended: () -> Void = {}
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored private let undo = UndoManager()
    @ObservationIgnored private var concealed: [NSRange] = []

    @ObservationIgnored var appearance = AppearanceConfiguration() {
        didSet {
            guard appearance != oldValue else { return }
            applyColors()
            restyle()
        }
    }

    /// 固定項目の欄の文字の大きさ
    static let fieldSize: CGFloat = 12
    private var size: CGFloat { scrollView == nil ? Self.fieldSize : 14 }

    var text: String { textView.string }
    var isComposing: Bool { textView.hasMarkedText() }
    private var isSingleLine: Bool { kind == .section(.goal) }

    init(_ kind: Kind, label: String) {
        self.kind = kind
        let fills = kind == .note || kind == .daily
        // 高さを内容から確実に測れるように、固定項目では、全体の配置を先に決める方式を使う。
        textView = PaneTextView(usingTextLayoutManager: fills)
        scrollView = fills ? NSScrollView() : nil
        super.init()

        textView.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = false
        textView.usesFindBar = fills
        textView.isIncrementalSearchingEnabled = fills
        // 「---」や引用符が別の文字に変わると、Markdownとして読めなくなる。
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.textContainerInset = fills ? NSSize(width: 16, height: 12) : NSSize(width: 4, height: 5)
        textView.drawsBackground = false
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(label)
        if let scrollView {
            textView.minSize = .zero
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            textView.isVerticallyResizable = true
            textView.autoresizingMask = [.width]
            scrollView.documentView = textView
            scrollView.hasVerticalScroller = true
            scrollView.drawsBackground = false
        } else {
            textView.isVerticallyResizable = false
            textView.textContainer?.size.height = .greatestFiniteMagnitude
        }
        applyColors()
        restyle()
    }

    private func applyColors() {
        textView.insertionPointColor = appearance.palette == nil ? .textInsertionPointColor : appearance.accentColor ?? appearance.text
        textView.linkTextAttributes?[.foregroundColor] = appearance.palette == nil ? NSColor.linkColor : appearance.accentColor ?? .linkColor
    }

    /// 幅を決めたときに、内容がすべて入る高さ
    func height(width: CGFloat) -> CGFloat {
        guard let container = textView.textContainer, let layout = textView.layoutManager else { return 0 }
        let inset = textView.textContainerInset
        let size = NSSize(width: max(1, width - inset.width * 2), height: .greatestFiniteMagnitude)
        if container.size.width != size.width { container.size = size }
        layout.ensureLayout(for: container)
        return max(layout.usedRect(for: container).height, 16) + inset.height * 2
    }

    // MARK: 内容

    /// 別の文書の内容に入れ替える。
    func load(source: String, display: String) {
        (self.source, isDirty, error) = (source, false, nil)
        undo.removeAllActions()
        replaceText(with: display)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        if scrollView != nil { textView.scroll(.zero) }
    }

    /// ほかで変わった内容を反映する。編集中なら、何もしない。
    func update(source: String, display: String) {
        guard !isDirty, !isComposing else { return }
        self.source = source
        // 前後の空行だけの違いは、入力の途中かもしれないので変えない。
        guard kind == .frontmatter ? display != text : TaskBody.trimmed(display) != TaskBody.trimmed(text) else { return }
        replaceText(with: display)
    }

    func finishComposition() { if isComposing { textView.unmarkText() } }

    /// 違う部分だけを置き換え、カーソルとスクロールの位置を保つ。
    func replaceText(with new: String) {
        guard let storage = textView.textStorage else { return }
        if textView.string != new {
            let old = Array(textView.string.utf16), target = Array(new.utf16)
            let limit = min(old.count, target.count)
            var prefix = 0
            while prefix < limit, old[prefix] == target[prefix] { prefix += 1 }
            // サロゲートペアの途中では区切らない。
            if prefix > 0, UTF16.isLeadSurrogate(old[prefix - 1]) { prefix -= 1 }
            var suffix = 0
            while suffix < limit - prefix, old[old.count - 1 - suffix] == target[target.count - 1 - suffix] { suffix += 1 }
            if suffix > 0, UTF16.isTrailSurrogate(old[old.count - suffix]) { suffix -= 1 }

            let range = NSRange(location: prefix, length: old.count - prefix - suffix)
            let replacement = String(decoding: target[prefix..<(target.count - suffix)], as: UTF16.self)
            let selection = textView.selectedRange()
            let shift = target.count - old.count
            func moved(_ location: Int) -> Int {
                if location <= range.location { return location }
                return location >= NSMaxRange(range) ? location + shift : min(location, target.count - suffix)
            }
            storage.replaceCharacters(in: range, with: replacement)
            // 取り消しの記録は、置き換える前の位置を指しているので使えなくなる。
            undo.removeAllActions()
            restyle()
            let start = moved(selection.location), end = moved(NSMaxRange(selection))
            textView.setSelectedRange(NSRange(location: start, length: max(0, end - start)))
        } else {
            restyle()
        }
    }

    private func restyle() {
        guard let storage = textView.textStorage, !isComposing else { return }
        if kind == .frontmatter {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: Self.fieldSize - 1, weight: .regular), .foregroundColor: appearance.text,
            ]
            storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            textView.typingAttributes = attributes
        } else {
            concealed = MarkdownStyler.apply(to: storage, appearance, size: size)
            textView.typingAttributes = MarkdownStyler.baseAttributes(appearance, size: size)
        }
        contentChanged()
    }

    private func contentChanged() {
        if isEmpty != textView.string.isEmpty { isEmpty = textView.string.isEmpty }
        revision += 1
    }
}

extension TextPane: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        // 変換中の文字は、確定してから扱う。高さと、空かどうかの表示だけは合わせる。
        guard !isComposing else { return contentChanged() }
        isDirty = true
        restyle()
        changed()
    }

    func textDidEndEditing(_ notification: Notification) { ended() }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard isSingleLine, let text = replacementString, text.contains(where: \.isNewline) else { return true }
        // 貼り付けた改行は、空白にしてつなぐ。
        textView.insertText(text.split(whereSeparator: \.isNewline).joined(separator: " "), replacementRange: range)
        return false
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline) where isSingleLine:
            textView.window?.makeFirstResponder(nil)
        case #selector(NSResponder.insertTab) where scrollView == nil && kind != .frontmatter:
            textView.window?.selectNextKeyView(nil)
        case #selector(NSResponder.insertBacktab) where scrollView == nil:
            textView.window?.selectPreviousKeyView(nil)
        default:
            return false
        }
        return true
    }

    func textView(
        _ textView: NSTextView, willChangeSelectionFromCharacterRange old: NSRange, toCharacterRange new: NSRange
    ) -> NSRange {
        guard !isComposing else { return new }
        // 見えないIDの途中にカーソルを置かない。
        func adjusted(_ location: Int, forward: Bool) -> Int {
            guard let range = concealed.first(where: { $0.location < location && location < NSMaxRange($0) }) else { return location }
            return forward ? NSMaxRange(range) : range.location
        }
        if new.length == 0 {
            return NSRange(location: adjusted(new.location, forward: new.location >= old.location), length: 0)
        }
        let start = adjusted(new.location, forward: false), end = adjusted(NSMaxRange(new), forward: true)
        return NSRange(location: start, length: max(0, end - start))
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL else { return false }
        openLink(url)
        return true
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }
}
