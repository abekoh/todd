import AppKit
import Observation
import ToddCore

enum EditorDocument: Equatable, Sendable {
    case task(String)
    case daily(LocalDate)
}

/// 編集欄と、その自動保存を受け持つ。
///
/// 読み込みと保存は1つずつ順に行う。画面の文字列を変えるのは、利用者の入力と `replaceText` だけである。
@MainActor
@Observable
final class EditorController: NSObject {
    private static let foldingKey = "fixedPartFolded"

    @ObservationIgnored let scrollView: NSScrollView
    @ObservationIgnored let textView: NSTextView
    private(set) var document: EditorDocument?
    /// 固定項目とメモの区切りがあり、開閉できるか
    private(set) var canFold = false
    private(set) var referenceLinks: [TaskBody.ReferenceLink] = []
    var isFolded: Bool {
        didSet {
            defaults.set(isFolded, forKey: Self.foldingKey)
            updateFolding()
            textView.setSelectedRange(textView.selectedRange())
        }
    }

    /// 文字の配色
    @ObservationIgnored var appearance = AppearanceConfiguration() {
        didSet {
            guard appearance != oldValue else { return }
            textView.insertionPointColor = appearance.palette == nil ? .textInsertionPointColor : appearance.accentColor ?? appearance.text
            let link = appearance.palette == nil ? NSColor.linkColor : appearance.accentColor ?? .linkColor
            textView.linkTextAttributes?[.foregroundColor] = link
            restyle()
        }
    }

    @ObservationIgnored var openTask: (String) -> Void = { _ in }
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored var titleOfTask: (String) -> String? = { _ in nil }
    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }

    @ObservationIgnored private let service: TaskService
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let saveDelay: Duration
    @ObservationIgnored private let undo = UndoManager()
    /// 最後に読み書きしたファイルの内容
    @ObservationIgnored private var saved = ""
    /// 編集中の内容の元になった本文。保存時に、ほかでの変更と見分けるために使う。
    @ObservationIgnored private var base = ""
    @ObservationIgnored private(set) var isDirty = false
    @ObservationIgnored private var concealed: [NSRange] = []
    @ObservationIgnored private(set) var foldedLength = 0
    @ObservationIgnored private var delayedSave: Task<Void, Never>?
    @ObservationIgnored private var lastOperation: Task<Void, Never>?

    init(service: TaskService, defaults: UserDefaults = .standard, saveDelay: Duration = .milliseconds(800)) {
        self.service = service
        self.defaults = defaults
        self.saveDelay = saveDelay
        isFolded = defaults.bool(forKey: Self.foldingKey)

        textView = NSTextView(usingTextLayoutManager: true)
        scrollView = NSScrollView()
        super.init()

        textView.delegate = self
        textView.textContentStorage?.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        // 「---」や引用符が別の文字に変わると、Markdownとして読めなくなる。
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.textContainerInset = NSSize(width: 16, height: 12)
        textView.drawsBackground = false
        textView.typingAttributes = MarkdownStyler.baseAttributes(appearance)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("本文")

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
    }

    // MARK: 読み込みと保存

    /// 編集中の内容を保存してから、別の文書を開く。
    func open(_ document: EditorDocument?) async {
        await enqueue { [self] in
            guard document != self.document else { return }
            finishComposition()
            textView.isEditable = false
            await save()
            // 保存できなかった内容は、別の文書で上書きする前に退避する。
            if isDirty { await rescue() }
            // 読み終えるまで前の文書のままにし、文書と表示中の本文が食い違う時間を作らない。
            var opened = document
            do {
                saved = try await read(document)
            } catch {
                saved = ""
                opened = nil
                reportError(error)
            }
            self.document = opened
            undo.removeAllActions()
            isDirty = false
            replaceText(with: withCurrentLabels(saved))
            base = textView.string
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            textView.scroll(.zero)
            textView.isEditable = self.document != nil
        }
    }

    /// ファイルの変更を反映する。未保存の編集があれば、次の保存のときに合わせる。
    func reloadIfChanged() async {
        await enqueue { [self] in
            guard let document, !isDirty, !textView.hasMarkedText() else { return }
            guard let current = try? await read(document), !isDirty, !textView.hasMarkedText() else { return }
            saved = current
            replaceText(with: withCurrentLabels(current))
            base = textView.string
        }
    }

    /// 未保存の編集をすぐに保存する。
    func flush() async {
        await enqueue { [self] in
            finishComposition()
            await save()
        }
    }

    private func save() async {
        delayedSave?.cancel()
        guard isDirty, let document else { return }
        let text = textView.string, base = base
        isDirty = false
        do {
            let result = switch document {
            case .task(let id):
                try await service.perform { try $0.saveBody(id, TaskBody(text), base: TaskBody(base)).text }
            case .daily(let date):
                try await service.perform { store -> String in
                    try store.setDailyNote(date, to: text)
                    return text
                }
            }
            saved = result
            if isDirty || textView.hasMarkedText() {
                // 保存している間に入力が進んだ。画面の内容は、保存した時点の内容から続いている。
                self.base = text
            } else {
                replaceText(with: withCurrentLabels(result))
                self.base = textView.string
            }
        } catch {
            isDirty = true
            reportError(error)
        }
    }

    /// 終了前の保存。失敗したら内容を退避する。
    func prepareToQuit() async {
        await flush()
        if isDirty { await rescue() }
    }

    private func rescue() async {
        let text = textView.string
        isDirty = false
        do {
            let url = try await service.perform { try $0.rescue(text) }
            reportError(ToddError(.failed, "編集内容を保存できなかったため、次の場所に残しました\n\(url.path)"))
        } catch {
            reportError(error)
        }
    }

    private func read(_ document: EditorDocument?) async throws -> String {
        switch document {
        case .task(let id): try await service.perform { try $0.body(of: id).text }
        case .daily(let date): try await service.perform { try $0.dailyNote(date) }
        case nil: ""
        }
    }

    /// 前の操作が終わってから実行する。
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = lastOperation
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        lastOperation = task
        await task.value
    }

    // MARK: 表示

    private func withCurrentLabels(_ text: String) -> String {
        TaskBody(text).updatingLinkLabels(titleOfTask).text
    }

    private func finishComposition() {
        if textView.hasMarkedText() { textView.unmarkText() }
    }

    /// 違う部分だけを置き換え、カーソルとスクロールの位置を保つ。
    private func replaceText(with new: String) {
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
        guard let storage = textView.textStorage, !textView.hasMarkedText() else { return }
        concealed = MarkdownStyler.apply(to: storage, appearance)
        textView.typingAttributes = MarkdownStyler.baseAttributes(appearance)
        referenceLinks = isTask ? TaskBody(textView.string).referenceLinks : []
        updateFolding()
    }

    private var isTask: Bool { if case .task = document { true } else { false } }

    private func updateFolding() {
        let length = isTask ? TaskBody(textView.string).fixedPartLength : nil
        canFold = length != nil
        let new = isFolded ? length ?? 0 : 0
        guard new != foldedLength, let storage = textView.textStorage else { return }
        foldedLength = new
        // 段落を列挙し直させて、隠すかどうかの判断をやり直す。
        textView.textContentStorage?.performEditingTransaction {
            storage.edited(.editedAttributes, range: NSRange(location: 0, length: storage.length), changeInLength: 0)
        }
    }
}

extension EditorController: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        // 変換中の文字は、確定してから扱う。
        guard !textView.hasMarkedText() else { return }
        isDirty = true
        restyle()
        delayedSave?.cancel()
        delayedSave = Task { [weak self, saveDelay] in
            try? await Task.sleep(for: saveDelay)
            guard !Task.isCancelled else { return }
            await self?.saveIfNotComposing()
        }
    }

    private func saveIfNotComposing() async {
        await enqueue { [self] in
            guard !textView.hasMarkedText() else { return }
            // この処理自体が保存待ちのタスクなので、`save` による取り消しを避ける。
            delayedSave = nil
            await save()
        }
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        range.location >= foldedLength
    }

    func textView(
        _ textView: NSTextView, willChangeSelectionFromCharacterRange old: NSRange, toCharacterRange new: NSRange
    ) -> NSRange {
        guard !textView.hasMarkedText() else { return new }
        func adjusted(_ location: Int, forward: Bool) -> Int {
            var location = max(location, foldedLength)
            // 見えないIDの途中にカーソルを置かない。
            if let range = concealed.first(where: { $0.location < location && location < NSMaxRange($0) }) {
                location = forward ? NSMaxRange(range) : range.location
            }
            return location
        }
        if new.length == 0 {
            let location = adjusted(new.location, forward: new.location >= old.location)
            return NSRange(location: location, length: 0)
        }
        let start = adjusted(new.location, forward: false), end = adjusted(NSMaxRange(new), forward: true)
        return NSRange(location: start, length: max(0, end - start))
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL else { return false }
        if url.scheme == MarkdownStyler.taskLinkScheme {
            openTask(String(url.absoluteString.dropFirst(MarkdownStyler.taskLinkScheme.count + 1)))
        } else {
            openLink(url)
        }
        return true
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }
}

extension EditorController: @preconcurrency NSTextContentStorageDelegate {
    func textContentManager(
        _ manager: NSTextContentManager, shouldEnumerate element: NSTextElement,
        options: NSTextContentManager.EnumerationOptions
    ) -> Bool {
        guard foldedLength > 0, let range = element.elementRange else { return true }
        return manager.offset(from: manager.documentRange.location, to: range.location) >= foldedLength
    }
}
