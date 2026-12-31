import AppKit
import Observation
import ToddCore

enum EditorDocument: Equatable, Sendable {
    case task(String)
    case daily(LocalDate)
}

/// 詳細に並ぶ編集欄の読み込みと、自動保存を受け持つ。
///
/// 読み込みと保存は1つずつ順に行う。保存するのは変わった欄だけなので、ほかの欄をAIが同時に書き換えても残る。
@MainActor
@Observable
final class EditorController {
    /// 編集できる固定項目。LinksとLogsは、文字としては編集しない。
    static let editableSections: [FixedSection] = [.context, .goal, .status, .nextAction]

    @ObservationIgnored let sections: [FixedSection: TextPane]
    @ObservationIgnored let frontmatter = TextPane(.frontmatter, label: "Frontmatter")
    @ObservationIgnored let memo = TextPane(.memo, label: "メモ")
    @ObservationIgnored let daily = TextPane(.daily, label: "Daily Note")
    @ObservationIgnored private let panes: [TextPane]

    private(set) var document: EditorDocument?
    private(set) var links: [TaskBody.ReferenceLink] = []
    private(set) var logs: [LogEntry] = []
    private(set) var memos: [TaskMemo] = []
    /// 開いているメモの位置
    private(set) var memoIndex = 0

    /// 文字の配色
    @ObservationIgnored var appearance = AppearanceConfiguration() {
        didSet { for pane in panes { pane.appearance = appearance } }
    }

    @ObservationIgnored var openTask: (String) -> Void = { _ in }
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored var dropEntry: (String) -> Void = { _ in }
    @ObservationIgnored var titleOfTask: (String) -> String? = { _ in nil }
    @ObservationIgnored var reportError: (any Error) -> Void = { _ in }

    @ObservationIgnored private let service: TaskService
    @ObservationIgnored private let saveDelay: Duration
    @ObservationIgnored private var delayedSave: Task<Void, Never>?
    @ObservationIgnored private var lastOperation: Task<Void, Never>?

    init(service: TaskService, saveDelay: Duration = .milliseconds(800)) {
        self.service = service
        self.saveDelay = saveDelay
        sections = Dictionary(uniqueKeysWithValues: Self.editableSections.map { ($0, TextPane(.section($0), label: $0.rawValue)) })
        panes = [frontmatter] + Self.editableSections.compactMap { [sections] in sections[$0] } + [memo, daily]
        for pane in panes {
            pane.openLink = { [weak self] in self?.open(link: $0) }
            if pane.scrollView == nil { pane.textView.dropEntry = { [weak self] in self?.dropEntry($0) } }
            // 書きかけのYAMLを保存すると、タスクが別の場所へ動くことがあるので、欄を離れるまで待つ。
            if pane.kind == .frontmatter {
                pane.ended = { [weak self] in Task { await self?.saveFrontmatter() } }
            } else {
                pane.changed = { [weak self] in self?.scheduleSave() }
            }
        }
    }

    var isDirty: Bool { panes.contains(where: \.isDirty) }

    private func open(link url: URL) {
        if url.scheme == MarkdownStyler.taskLinkScheme {
            openTask(String(url.absoluteString.dropFirst(MarkdownStyler.taskLinkScheme.count + 1)))
        } else {
            openLink(url)
        }
    }

    // MARK: 読み込み

    private enum Content: Sendable {
        case task(TaskStore.Content)
        case daily(String)
        case none
    }

    /// 編集中の内容を保存してから、別の文書を開く。
    func open(_ document: EditorDocument?) async {
        await enqueue { [self] in
            guard document != self.document else { return }
            delayedSave?.cancel()
            for pane in panes {
                pane.finishComposition()
                pane.textView.isEditable = false
            }
            await save(panes)
            // 保存できなかった内容は、別の文書で上書きする前に退避する。
            if isDirty { await rescue() }
            // 読み終えるまで前の文書のままにし、文書と表示中の本文が食い違う時間を作らない。
            var opened = document, content = Content.none
            do {
                content = try await read(document)
            } catch {
                opened = nil
                reportError(error)
            }
            self.document = opened
            (memoIndex, memo.source) = (0, "")
            show(content) { $0.load(source: $1, display: $2) }
            for pane in panes { pane.textView.isEditable = opened != nil }
        }
    }

    /// ファイルの変更を反映する。編集中の欄はそのままにする。
    func reloadIfChanged() async { await enqueue { [self] in await reload() } }

    private func reload() async {
        guard let document, let content = try? await read(document) else { return }
        show(content) { $0.update(source: $1, display: $2) }
    }

    private func read(_ document: EditorDocument?) async throws -> Content {
        switch document {
        case .task(let id): .task(try await service.perform { try $0.content(of: id) })
        case .daily(let date): .daily(try await service.perform { try $0.dailyNote(date) })
        case nil: .none
        }
    }

    private func show(_ content: Content, _ put: (TextPane, _ source: String, _ display: String) -> Void) {
        func fill(_ pane: TextPane, _ source: String) { put(pane, source, withCurrentLabels(source)) }
        var body = TaskBody(""), frontmatterText = "", note = ""
        switch content {
        case .task(let task): (body, frontmatterText) = (task.body, task.frontmatter)
        case .daily(let text): note = text
        case .none: break
        }
        put(frontmatter, frontmatterText, frontmatterText)
        for (section, pane) in sections { fill(pane, body.section(section) ?? "") }
        fill(daily, note)

        let links = body.referenceLinks, logs = body.logs, memos = body.completeMemos
        if links != self.links { self.links = links }
        if logs != self.logs { self.logs = logs }
        // 開いているメモは、ほかで増減しても追いかける。
        let index = position(of: TaskMemo(memo.source), in: memos)
        if index != memoIndex { memoIndex = index }
        if memos != self.memos { self.memos = memos }
        fill(memo, memos[memoIndex].text)
    }

    private func position(of memo: TaskMemo, in memos: [TaskMemo]) -> Int {
        if memos.indices.contains(memoIndex), memos[memoIndex] == memo { return memoIndex }
        return memos.firstIndex(of: memo)
            ?? memos.firstIndex { $0.title == memo.title && $0.isAIGenerated == memo.isAIGenerated }
            ?? min(memoIndex, memos.count - 1)
    }

    // MARK: 保存

    private func scheduleSave() {
        delayedSave?.cancel()
        delayedSave = Task { [weak self, saveDelay] in
            try? await Task.sleep(for: saveDelay)
            guard !Task.isCancelled else { return }
            await self?.saveIfNotComposing()
        }
    }

    private func saveIfNotComposing() async {
        await enqueue { [self] in
            await save(panes.filter { $0.kind != .frontmatter && !$0.isComposing })
        }
    }

    /// ほかの欄で変換が始まっているかもしれないので、frontmatterだけを保存する。
    private func saveFrontmatter() async { await enqueue { [self] in await save([frontmatter]) } }

    /// 未保存の編集をすぐに保存する。
    func flush() async {
        await enqueue { [self] in
            delayedSave?.cancel()
            for pane in panes { pane.finishComposition() }
            await save(panes)
        }
    }

    private func save(_ panes: [TextPane]) async {
        guard let document else { return }
        var hasSaved = false
        for pane in panes where pane.isDirty {
            let text = pane.text
            pane.isDirty = false
            do {
                try await save(pane, text, document)
                if pane.error != nil { pane.error = nil }
                hasSaved = true
            } catch {
                pane.isDirty = true
                // 書き方の誤りは、直せるように欄の下に示す。
                if let error = error as? ToddError, error.code == .invalidInput || pane.kind == .frontmatter {
                    pane.error = error.message
                } else {
                    reportError(error)
                }
            }
        }
        if hasSaved { await reload() }
    }

    private func save(_ pane: TextPane, _ text: String, _ document: EditorDocument) async throws {
        switch (pane.kind, document) {
        case (.section(let section), .task(let id)):
            try await service.perform { _ = try $0.setSection(id, section, to: text) }
        case (.frontmatter, .task(let id)):
            let base = pane.source
            try await service.perform { _ = try $0.saveFrontmatter(id, text, base: base) }
        case (.memo, .task(let id)):
            let base = TaskMemo(pane.source), index = memoIndex
            memoIndex = try await service.perform { try $0.saveMemo(id, text, base: base, at: index) }
            // 「---」で分けたら、カーソルのある最後のメモを開いたままにする。
            guard try TaskBody.memos(in: text).count > 1, let current = try? TaskBody.memos(in: pane.text).last else { break }
            pane.source = try TaskBody.memos(in: text).last!.text
            pane.replaceText(with: current.text)
            return
        case (.daily, .daily(let date)):
            try await service.perform { try $0.setDailyNote(date, to: text) }
        default: return
        }
        pane.source = text
    }

    /// 終了前の保存。失敗したら内容を退避する。
    func prepareToQuit() async {
        await flush()
        if isDirty { await rescue() }
    }

    private func rescue() async {
        let text = panes.filter(\.isDirty).map(\.text).joined(separator: "\n\n---\n\n")
        for pane in panes { pane.isDirty = false }
        do {
            let url = try await service.perform { try $0.rescue(text) }
            reportError(ToddError(.failed, "編集内容を保存できなかったため、次の場所に残しました\n\(url.path)"))
        } catch {
            reportError(error)
        }
    }

    /// 保存できないfrontmatterの編集をやめ、ファイルの内容に戻す。
    func revertFrontmatter() {
        frontmatter.load(source: frontmatter.source, display: frontmatter.source)
        Task { await reloadIfChanged() }
    }

    // MARK: メモ

    func selectMemo(_ index: Int) async {
        await enqueue { [self] in
            guard index != memoIndex, await settleMemo(), memos.indices.contains(index) else { return }
            openMemo(index)
        }
    }

    func addMemo() async {
        await changeMemos { store, id, _ in try store.addMemo(id) }
    }

    func deleteMemo(_ index: Int) async {
        let opened = memoIndex
        await changeMemos { store, id, memos in
            guard memos.indices.contains(index) else { return opened }
            try store.deleteMemo(id, memos[index], at: index)
            return opened >= index ? opened - 1 : opened
        }
    }

    func moveMemo(_ index: Int, to destination: Int) async {
        await changeMemos { store, id, memos in
            guard memos.indices.contains(index), index != destination else { return index }
            try store.moveMemo(id, memos[index], from: index, to: destination)
            return destination
        }
    }

    /// メモの並びを変え、返された位置のメモを開く。
    private func changeMemos(_ change: @escaping @Sendable (TaskStore, String, [TaskMemo]) throws -> Int) async {
        await enqueue { [self] in
            guard case .task(let id) = document, await settleMemo() else { return }
            do {
                // 開いていたメモを保存したあとの内容を渡す。
                let memos = memos
                let index = try await service.perform { try change($0, id, memos) }
                await reload()
                if self.memos.indices.contains(index) { openMemo(index) }
            } catch {
                reportError(error)
            }
        }
    }

    /// 開いているメモを保存する。保存できない内容が残っていれば `false` を返し、そのメモを開いたままにする。
    private func settleMemo() async -> Bool {
        memo.finishComposition()
        await save([memo])
        return !memo.isDirty
    }

    private func openMemo(_ index: Int) {
        memoIndex = index
        memo.load(source: memos[index].text, display: withCurrentLabels(memos[index].text))
    }

    private func withCurrentLabels(_ text: String) -> String {
        TaskBody(text).updatingLinkLabels(titleOfTask).text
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
}
