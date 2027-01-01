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
    @ObservationIgnored let note = TextPane(.note, label: "Note")
    @ObservationIgnored let daily = TextPane(.daily, label: "Daily Note")
    @ObservationIgnored private let panes: [TextPane]

    private(set) var document: EditorDocument?
    private(set) var links: [TaskBody.ReferenceLink] = []
    private(set) var logs: [LogEntry] = []
    private(set) var notes: [TaskNote] = []
    /// 開いているNoteの位置
    private(set) var noteIndex = 0

    /// 表示と編集を切り替えたNote。アプリを終えるまで覚える。
    private var readingChoices: [NoteIdentity: Bool] = [:]

    /// 文字の配色
    @ObservationIgnored var appearance = AppearanceConfiguration() {
        didSet { for pane in panes { pane.appearance = appearance } }
    }

    @ObservationIgnored var openTask: (String) -> Void = { _ in }
    @ObservationIgnored var openLink: (URL) -> Void = { _ in }
    @ObservationIgnored var openAttachment: (String) -> Void = { _ in }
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
        panes = [frontmatter] + Self.editableSections.compactMap { [sections] in sections[$0] } + [note, daily]
        for pane in panes {
            pane.openLink = { [weak self] in self?.open(link: $0) }
            if pane.scrollView == nil { pane.textView.dropEntry = { [weak self] in self?.dropEntry($0) } }
            if pane.kind == .note || pane.kind == .daily {
                pane.textView.attach = { [weak self, weak pane] in
                    guard let self, let pane else { return }
                    attach($0, in: pane)
                }
            }
            // 書きかけのYAMLを保存すると、タスクが別の場所へ動くことがあるので、欄を離れるまで待つ。
            if pane.kind == .frontmatter {
                pane.ended = { [weak self] in Task { await self?.saveFrontmatter() } }
            } else {
                pane.changed = { [weak self] in self?.scheduleSave() }
            }
        }
    }

    var isDirty: Bool { panes.contains(where: \.isDirty) }

    /// 本文のリンクを開く。編集欄でも、表示でも、同じ規則にする。
    func open(link url: URL) {
        if url.scheme == MarkdownStyler.taskLinkScheme {
            openTask(String(url.absoluteString.dropFirst(MarkdownStyler.taskLinkScheme.count + 1)))
        } else if url.scheme == MarkdownStyler.attachmentScheme {
            openAttachment(String(url.absoluteString.dropFirst(MarkdownStyler.attachmentScheme.count + 1)))
        } else {
            openLink(url)
        }
    }

    // MARK: 表示と編集

    private struct NoteIdentity: Hashable {
        let document: String
        let title: String?
        let isAIGenerated: Bool
    }

    private var openedIdentity: NoteIdentity? {
        switch document {
        case .task(let id):
            notes.indices.contains(noteIndex)
                ? NoteIdentity(document: id, title: notes[noteIndex].title, isAIGenerated: notes[noteIndex].isAIGenerated) : nil
        case .daily(let date): NoteIdentity(document: date.description, title: nil, isAIGenerated: false)
        case nil: nil
        }
    }

    /// 開いているNoteかDaily Noteを、表示しているか。AIのNoteは表示、オーナーのものは編集から始める。
    var isReading: Bool { openedIdentity.map { readingChoices[$0] ?? $0.isAIGenerated } ?? false }

    /// 表示と編集を切り替える。変換中の文字は確定し、まだ保存していない内容も表示に含める。
    func toggleReading() {
        guard let identity = openedIdentity else { return }
        note.finishComposition()
        daily.finishComposition()
        readingChoices[identity] = !isReading
    }

    // MARK: 添付

    /// コピーが終わったら、カーソルの位置にリンクを入れる。その間に別の文書やNoteを開いていたら、添付を取り消す。
    private func attach(_ content: PaneTextView.AttachmentContent, in pane: TextPane) {
        let target: Attachment.Target
        switch document {
        case .task(let id): target = .task(id)
        case .daily(let date): target = .daily(date)
        case nil: return
        }
        let document = document, loads = pane.loads, service = service
        Task {
            do {
                let added = try await service.performAside { store in
                    switch content {
                    case .files(let files): return try store.attach(files, to: target)
                    case .image(let data):
                        // 画面の画像はTIFFで渡されることが多いので、PNGにそろえる。
                        guard let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else {
                            throw ToddError(.invalidInput, "クリップボードの画像を読み取れません")
                        }
                        return [try store.attach(png: png, to: target)]
                    }
                }
                // 文書の切り替えと重ならないように、順番を待って入れる。
                await enqueue { [self] in
                    guard self.document == document, pane.loads == loads, pane.textView.isEditable else {
                        try? await service.performAside { $0.discard(added) }
                        return reportError(ToddError(.failed, "コピーしている間に表示が切り替わったため、添付を取りやめました。もう一度添付してください"))
                    }
                    pane.insert(added.map(\.link).joined(separator: "\n"))
                }
            } catch {
                reportError(error)
            }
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
            (noteIndex, note.source) = (0, "")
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
        var body = TaskBody(""), frontmatterText = "", dailyText = ""
        switch content {
        case .task(let task): (body, frontmatterText) = (task.body, task.frontmatter)
        case .daily(let text): dailyText = text
        case .none: break
        }
        put(frontmatter, frontmatterText, frontmatterText)
        for (section, pane) in sections { fill(pane, body.section(section) ?? "") }
        fill(daily, dailyText)

        let links = body.referenceLinks, logs = body.logs, notes = body.completeNotes
        if links != self.links { self.links = links }
        if logs != self.logs { self.logs = logs }
        // 開いているNoteは、ほかで増減しても追いかける。
        let index = position(of: TaskNote(note.source), in: notes), identity = openedIdentity
        if index != noteIndex { noteIndex = index }
        if notes != self.notes { self.notes = notes }
        fill(note, notes[noteIndex].text)
        // 題名が変わっても、表示と編集のどちらだったかを引き継ぐ。
        if let identity, let renamed = openedIdentity, renamed != identity, !notes.contains(where: { $0.title == identity.title }),
           let choice = readingChoices.removeValue(forKey: identity) {
            readingChoices[renamed] = choice
        }
    }

    private func position(of note: TaskNote, in notes: [TaskNote]) -> Int {
        if notes.indices.contains(noteIndex), notes[noteIndex] == note { return noteIndex }
        return notes.firstIndex(of: note)
            ?? notes.firstIndex { $0.title == note.title && $0.isAIGenerated == note.isAIGenerated }
            ?? min(noteIndex, notes.count - 1)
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
        case (.note, .task(let id)):
            let base = TaskNote(pane.source), index = noteIndex
            noteIndex = try await service.perform { try $0.saveNote(id, text, base: base, at: index) }
            // 「---」で分けたら、カーソルのある最後のNoteを開いたままにする。
            guard try TaskBody.notes(in: text).count > 1, let current = try? TaskBody.notes(in: pane.text).last else { break }
            pane.source = try TaskBody.notes(in: text).last!.text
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

    // MARK: Note

    func selectNote(_ index: Int) async {
        await enqueue { [self] in
            guard index != noteIndex, await settleNote(), notes.indices.contains(index) else { return }
            openNote(index)
        }
    }

    func addNote() async {
        await changeNotes { store, id, _ in try store.addNote(id) }
    }

    func deleteNote(_ index: Int) async {
        let opened = noteIndex
        await changeNotes { store, id, notes in
            guard notes.indices.contains(index) else { return opened }
            try store.deleteNote(id, notes[index], at: index)
            return opened >= index ? opened - 1 : opened
        }
    }

    func moveNote(_ index: Int, to destination: Int) async {
        await changeNotes { store, id, notes in
            guard notes.indices.contains(index), index != destination else { return index }
            try store.moveNote(id, notes[index], from: index, to: destination)
            return destination
        }
    }

    /// Noteの並びを変え、返された位置のNoteを開く。
    private func changeNotes(_ change: @escaping @Sendable (TaskStore, String, [TaskNote]) throws -> Int) async {
        await enqueue { [self] in
            guard case .task(let id) = document, await settleNote() else { return }
            do {
                // 開いていたNoteを保存したあとの内容を渡す。
                let notes = notes
                let index = try await service.perform { try change($0, id, notes) }
                await reload()
                if self.notes.indices.contains(index) { openNote(index) }
            } catch {
                reportError(error)
            }
        }
    }

    /// 開いているNoteを保存する。保存できない内容が残っていれば `false` を返し、そのNoteを開いたままにする。
    private func settleNote() async -> Bool {
        note.finishComposition()
        await save([note])
        return !note.isDirty
    }

    private func openNote(_ index: Int) {
        noteIndex = index
        note.load(source: notes[index].text, display: withCurrentLabels(notes[index].text))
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
