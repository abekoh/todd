import AppKit
import Observation
import ToddCore

struct NewTaskRequest: Identifiable {
    let id = UUID()
    /// サブタスクを作る場合の親
    var parent: TaskItem?
    /// もとになるタイムライン項目
    var entry: TimelineEntry?
}

enum PurgeRequest: Equatable {
    case task(DeletedTask)
    /// ゴミ箱を空にする
    case all
}

struct GroupNameRequest: Identifiable {
    let id = UUID()
    /// 名前を変えるグループ。`nil` なら新しく作る。
    var group: GroupDefinition?
}

@MainActor
@Observable
public final class AppModel {
    private(set) var snapshot: TaskSnapshot?
    private(set) var tree: [GroupNode] = []
    private(set) var problems: [FileProblem] = []
    private(set) var deletedTasks: [DeletedTask] = []
    private(set) var trash: [TrashNode] = []
    private(set) var selection: OutlineKey?
    /// 開閉と表示。まだ書き込んでいない操作も含む。
    private(set) var layout = LayoutConfiguration()

    var newTask: NewTaskRequest?
    var startRequest: StartRequest?
    /// Grillを始める前の画面を出しているタスク
    var grillRequest: TaskItem?
    var groupName: GroupNameRequest?
    /// 開いている完了の画面
    var completion: CompletionReview?
    /// 完全に削除してよいか確認中のもの
    var pendingPurge: PurgeRequest?
    var errorMessage: String? {
        didSet { if oldValue == nil { showsErrorInSettings = isSettingsActive } }
    }
    /// 最後に操作したのが設定のウィンドウか。確認や警告を、操作したウィンドウに出すために使う。
    @ObservationIgnored var isSettingsActive = false
    private(set) var showsErrorInSettings = false

    let editor: EditorController
    let chat: ChatController
    let timeline: TimelineController
    let plugins: PluginController
    let sync: SyncController
    let repositories: RepositoryController
    let paths: ToddPaths
    let sites: SiteInformation
    let notifications = ChatNotifications()
    @ObservationIgnored private(set) lazy var noteDisplay = makeNoteDisplay()
    @ObservationIgnored private(set) lazy var noteWindows = NoteWindows(model: self)

    @ObservationIgnored let service: TaskService
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var observer: StateChangeObserver?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var purgeTimer: Timer?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var needsRefresh = false
    /// `todd select` による変更と、自分が書いた値とを見分けるための記録
    @ObservationIgnored private var recordedSelection: String?
    @ObservationIgnored private var pendingRecords = 0
    /// まだ書き込んでいない開閉の操作。ほかのMacの変更を消さないように、結果ではなく操作を覚えておく。
    @ObservationIgnored private var layoutChanges: [(id: UUID, apply: LayoutChange)] = []
    @ObservationIgnored private var savingLayout: Task<Void, Never>?

    typealias LayoutChange = @Sendable (inout LayoutConfiguration) -> Void

    public convenience init() throws {
        let paths = try ToddPaths.resolveForApp()
        let store = try TaskStore(paths: paths)
        try self.init(store: store, defaults: .standard, chat: ChatController(tasks: store), timeline: TimelineController(paths: paths))
    }

    init(
        store: TaskStore, defaults: UserDefaults, chat: ChatController, timeline: TimelineController, repositories: RepositoryController? = nil, sites: SiteInformation? = nil,
        syncDelay: Duration = .seconds(30)
    ) throws {
        paths = store.paths
        sync = SyncController(paths: store.paths, delay: syncDelay)
        self.chat = chat
        self.timeline = timeline
        self.repositories = repositories ?? RepositoryController(paths: store.paths)
        self.sites = sites ?? SiteInformation(folder: store.paths.localRoot.appending(path: "favicons", directoryHint: .isDirectory))
        service = TaskService(store: store)
        editor = EditorController(service: service)
        plugins = PluginController(tasks: store, timeline: timeline)
        try store.prepare()
        recordedSelection = try store.selectedTask()
        let migrated = Result { try SettingsMigration(tasks: store, defaults: defaults).run() }
        // 隠しているタイムラインが、起動の直後に一瞬見えないようにする。
        layout = (try? store.configuration().layout) ?? layout

        editor.openTask = { [weak self] id in self?.select(.task(id)) }
        editor.openLink = { [weak self] url in self?.openLink(url) }
        editor.openAttachment = { [weak self] link in self?.openAttachment(link) }
        editor.dropEntry = { [weak self] id in self?.addLink(entry: id) }
        editor.titleOfTask = { [weak self] id in self?.snapshot?[id]?.title }
        editor.reportError = { [weak self] error in self?.report(error) }
        chat.reportError = { [weak self] error in self?.report(error) }
        self.repositories.reportError = { [weak self] error in self?.report(error) }
        timeline.reportError = { [weak self] error in self?.report(error) }
        plugins.reportError = { [weak self] error in self?.report(error) }
        timeline.reloadTasks = { [weak self] in await self?.refresh() }
        timeline.didFetch = { [weak self] in
            guard let self else { return }
            let records = self.timeline.store, catalog = self.timeline.catalog
            _ = await attempt { store in try records.recordEvents(in: store) { catalog[$0]?.name } }
            await refresh()
        }
        chat.notify = { [weak self] alert in
            guard let self else { return }
            notifications.post(alert, title: alert.task.flatMap { self.snapshot?[$0]?.title } ?? "チャット")
        }
        chat.isInFront = { NSApp?.isActive == true }
        notifications.open = { [weak self] id, task in self?.openChat(id, of: task) }
        chat.openLink = { [weak self] url in self?.openLink(url) }
        chat.timelineReference = { [weak timeline] id in timeline.flatMap { timeline in timeline.entry(id).map(timeline.reference) } }
        // ゴミ箱のタスクは一覧にないので、端末に落とせない。
        chat.taskReference = { [weak self] id in self?.snapshot?[id].map { "TODDのタスク \($0.id)" } }
        watcher = FolderWatcher(folder: store.paths.dataRoot) { [weak self] in
            self?.setNeedsRefresh()
            self?.sync.folderChanged()
        }
        observer = StateChangeObserver { [weak self] in
            self?.readSelection()
            Task { await self?.chat.sync() }
            Task { await self?.timeline.reload() }
            self?.plugins.reload()
            Task { await self?.reloadPlugins() }
            Task { await self?.openRequestedCompletion() }
            self?.sync.recordsChanged()
        }
        // 日付の切り替えと、スリープからの復帰に気付くために、定期的に読み直す。
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsRefresh() }
        }
        purgeTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.purgeExpired() } }
        }
        chat.isSettingsActive = { [weak self] in self?.isSettingsActive == true }
        if case .failure(let error) = migrated { report(error) }
    }

    public func start() async {
        notifications.start()
        await refresh()
        if let id = recordedSelection, snapshot?[id] != nil { select(.task(id)) }
        await openRequestedCompletion()
        async let timeline: Void = timeline.start()
        async let sync: Void = sync.start()
        plugins.start()
        await chat.start(agent: agent)
        await purgeExpired()
        _ = await (timeline, sync)
    }

    public func prepareToQuit() async {
        await editor.prepareToQuit()
        await saveLayout()
        chat.stop()
        timeline.stop()
        plugins.stop()
        await sync.stop()
    }

    // MARK: 読み込み

    private func setNeedsRefresh() {
        Task { await refresh() }
    }

    /// 重なった要求はまとめ、最後の要求より後の状態を必ず読む。
    func refresh() async {
        needsRefresh = true
        if let refreshing { return await refreshing.value }
        let task = Task { @MainActor in
            while needsRefresh {
                needsRefresh = false
                await load()
            }
            refreshing = nil
        }
        refreshing = task
        await task.value
    }

    private func load() async {
        // 読んでいる間に書き込みが終わった操作も重ね、書き込む前に読んだ内容で画面が戻らないようにする。
        let unsaved = layoutChanges
        do {
            let (snapshot, problems, deleted) = try await service.perform { try $0.outlineSnapshot() }
            if deleted != deletedTasks { (deletedTasks, trash) = (deleted, TrashNode.tree(of: deleted)) }
            let tree = snapshot.tree()
            self.snapshot = snapshot
            var layout = snapshot.configuration.layout
            let added = layoutChanges.filter { change in !unsaved.contains { $0.id == change.id } }
            for change in unsaved + added { change.apply(&layout) }
            if layout != self.layout { self.layout = layout }
            if tree != self.tree { self.tree = tree }
            if problems != self.problems { self.problems = problems }
        } catch {
            report(error)
            return
        }
        if case .task(let id) = selection, snapshot?[id] == nil { selection = nil }
        if case .trashed = selection, selectedDeletedTask == nil { selection = nil }
        await editor.open(document(for: selection))
        await editor.reloadIfChanged()
        await noteWindows.reload()
        if let snapshot {
            await timeline.updateTasks(snapshot, service: service)
            plugins.update(configuration: snapshot.configuration.plugins, selection: selectedTask?.id)
        }
    }

    /// Noteを表示する部品。リンクは、編集欄と同じ規則で開く。別のタスクを開くときは、`showMain` でメインのウィンドウを前に出す。
    func makeNoteDisplay(showMain: @escaping () -> Void = {}) -> NoteDisplayView {
        NoteDisplayView(paths: paths) { [weak self] url in
            self?.editor.open(link: url)
            if url.scheme == MarkdownStyler.taskLinkScheme { showMain() }
        } openExternalLink: { [weak self] in self?.openLink($0) }
    }

    // MARK: 開閉と表示

    /// すぐ画面に反映し、続けて操作した分をまとめて書き込む。
    func changeLayout(_ change: @escaping LayoutChange) {
        change(&layout)
        layoutChanges.append((UUID(), change))
        savingLayout?.cancel()
        savingLayout = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { await saveLayout() }
        }
    }

    private func saveLayout() async {
        let changes = layoutChanges
        guard !changes.isEmpty else { return }
        let applied = changes.map(\.apply)
        await attempt { store in
            try store.updateConfiguration { configuration in
                for change in applied { change(&configuration.layout) }
            }
        }
        // 先に外し、書き込んだあとにほかのMacが変えた分を、読み直したときに打ち消さないようにする。
        let saved = Set(changes.map(\.id))
        layoutChanges.removeAll { saved.contains($0.id) }
        await refresh()
    }

    /// ファイルを読み直し、作業のAIの状態も問い合わせる。
    func recheck() async {
        await chat.sync()
        await refresh()
    }

    // MARK: 選択

    var selectedTask: TaskItem? {
        guard case .task(let id) = selection else { return nil }
        return snapshot?[id]
    }

    var selectedDeletedTask: DeletedTask? {
        guard case .trashed(let id) = selection else { return nil }
        return deletedTasks.first { $0.id == id }
    }

    /// 選んだ行で開く文書。日付のない見出しでは `nil` を返す。
    func document(for key: OutlineKey?) -> EditorDocument? {
        switch key {
        case .task(let id): .task(id)
        case .day(let date): .daily(date)
        case .group(let group): snapshot?.date(of: group).map(EditorDocument.daily)
        // ゴミ箱のタスクは読むだけなので、保存先を持つ編集欄では開かない。
        case .trash, .trashed, nil: nil
        }
    }

    func select(_ key: OutlineKey?) {
        if case .task(let id) = key, snapshot?[id] == nil {
            errorMessage = "リンク先のタスクが見つかりません"
            return
        }
        guard key != selection else { return }
        selection = key
        let id: String? = if case .task(let id) = key { id } else { nil }
        plugins.select(id)
        pendingRecords += 1
        recordedSelection = id
        Task {
            defer { pendingRecords -= 1 }
            await editor.open(document(for: key))
            await attempt { try $0.selectTask(id) }
        }
    }

    private func readSelection() {
        guard pendingRecords == 0 else { return }
        Task {
            guard let id = try? await service.perform({ try $0.selectedTask() }),
                  pendingRecords == 0, id != recordedSelection else { return }
            await refresh()
            guard snapshot?[id] != nil else { return }
            select(.task(id))
        }
    }

    // MARK: 操作

    /// 作ったタスクに、AIで何をするか
    enum Assist { case none, draft, grill }

    /// 既定のAI
    var agent: ChatAgent { snapshot?.configuration.agent ?? .claude }
    /// 常駐のほかは、オーナーがAIを選んで始めたものなので、やり直すときも変えない。
    func agentForNewConversation(in tab: ChatTab) -> ChatAgent { tab.kind == .resident ? agent : tab.agent }

    /// AIと追加の依頼を尋ねてからGrillを始める。途中のGrillがあれば、尋ねずに前面に出す。
    func requestGrill(_ item: TaskItem) {
        if chat.tabs.contains(where: { $0.task == item.id && $0.isOngoingGrill }) {
            chat.startGrill(item.id, agent: agent)
        } else {
            grillRequest = item
        }
    }

    func retryDraft(_ task: String) {
        let last = chat.tabs.last { $0.kind == .draft && $0.task == task }
        chat.startDraft(task, agent: last?.agent ?? agent)
    }

    /// タイムライン項目から作るときは、件名とリンクを入れる。項目のIDは、AIを起動するときに伝わる。
    func addTask(
        title: String, parent: String?, from entry: TimelineEntry? = nil, assist: Assist = .none, options: AgentOptions? = nil
    ) {
        let options = options ?? AgentOptions(agent: agent)
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let timeline = timeline.store
            let item = await attempt { store in
                if let entry { return try timeline.addTask(from: entry, title: title.isEmpty ? nil : title, to: store) }
                return try store.add(
                    title: title.isEmpty ? "新しいタスク" : title, to: parent.map { .parent($0) } ?? .group(.builtIn(.draft))
                )
            }
            await refresh()
            guard let item else { return }
            select(.task(item.id))
            switch assist {
            case .none: break
            case .draft: chat.startDraft(item.id, agent: options.agent, model: options.model, effort: options.effort)
            case .grill: chat.startGrill(item.id, agent: options.agent, model: options.model, effort: options.effort)
            }
        }
    }

    func addLink(_ entry: TimelineEntry, to task: String) {
        if let source = entry.sourceTaskID {
            run { _ = try $0.addLink(task, toTask: source) }
        } else if let url = entry.url {
            run { _ = try $0.addLink(task, url: url, title: entry.title) }
        }
    }

    /// 選択中のタスクに、タイムライン項目のリンクを加える。
    func addLink(entry id: String) {
        guard let task = selectedTask, let entry = timeline.entry(id) else { return }
        guard entry.url != nil || entry.sourceTaskID != nil else { return errorMessage = "この項目にはリンクがありません" }
        addLink(entry, to: task.id)
    }

    /// オーナーが入力したリンクを加える。題名がなければ、あとから調べて付ける。
    ///
    /// ページを自動で読みに行くのは、ここで加えたものだけにする。AIが書いたURLには、外部に送りたい情報が
    /// 埋め込まれているおそれがあり、読みに行くだけで漏れてしまう。
    func addLink(_ input: String, title: String, to task: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.completedURL(input) else { return errorMessage = "開けるURLを入力してください: \(input)" }
        let timeline = timeline.store
        Task {
            let known = title.isEmpty ? (try? timeline.title(of: url.absoluteString)) ?? nil : title
            guard await attempt({ _ = try $0.addLink(task, url: url.absoluteString, title: known) }) != nil else { return }
            await refresh()
            guard known == nil, let found = await sites.title(of: url) else { return }
            // 待っている間にオーナーが書き換えていたら、そのままにする。
            _ = try? await service.perform { store in
                guard let link = try store.body(of: task).referenceLinks.first(where: { $0.url == url && $0.title == url.absoluteString }) else { return }
                _ = try store.updateLink(task, link, url: url.absoluteString, title: found)
            }
            await refresh()
        }
    }

    func updateLink(_ link: TaskBody.ReferenceLink, _ input: String, title: String, in task: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.completedURL(input) else { return errorMessage = "開けるURLを入力してください: \(input)" }
        run { _ = try $0.updateLink(task, link, url: url.absoluteString, title: title.isEmpty ? nil : title) }
    }

    func deleteLink(_ link: TaskBody.ReferenceLink, in task: String) { run { _ = try $0.deleteLink(task, link) } }

    /// `example.com/a` のように省かれた `https://` を補う。開けない種類のURLなら `nil`。
    static func completedURL(_ input: String) -> URL? {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.contains(where: \.isWhitespace) else { return nil }
        let hasScheme = input.contains("://") || input.lowercased().hasPrefix("mailto:")
        guard let url = URL(string: hasScheme ? input : "https://" + input), ExternalLink.isAllowed(url) else { return nil }
        return url.scheme?.lowercased() == "mailto" || url.host()?.contains(".") == true || url.host() == "localhost" ? url : nil
    }

    func rename(_ id: String, to title: String) { run { _ = try $0.edit(id, .init(title: title)) } }
    func setType(_ id: String, _ type: String) { run { _ = try $0.edit(id, .init(type: type)) } }
    func setWaiting(_ id: String, _ waiting: WaitingState?) { run { _ = try $0.setWaiting(id, waiting) } }
    func reopen(_ id: String) { run { _ = try $0.reopen(id) } }

    /// 完了の画面を開く。どの操作からも、必ずここを通す。
    func complete(_ item: TaskItem) {
        guard completion == nil, !item.isDone else { return }
        let subtasks = snapshot?.subtasks(of: item.id).filter { !$0.isDone } ?? []
        completion = CompletionReview(item, subtasks: subtasks, chat: chat, plugins: plugins.completions(subtasks.map(\.id) + [item.id]))
    }

    /// プラグインのボタン。保存した内容を渡すので、先に保存する。
    func requestPlugin(_ plugin: Plugin, _ action: PluginManifest.Action) {
        // URLを開くだけのボタンは、画面を挟まず、実行ファイルも呼ばない。
        if action.opensURL {
            guard let task = selectedTask?.id else { return }
            Task {
                if let data = await attempt({ try $0.data(of: task) }), let url = action.url(in: data) { openLink(url) }
            }
            return
        }
        let document = editor.document, noteIndex = editor.noteIndex
        Task {
            await editor.flush()
            let context = await attempt { store -> PluginContext in
                switch document {
                case .daily(let date): return PluginContext(daily: .init(date: date, text: try store.dailyNote(date)))
                case .task(let id):
                    var context = PluginContext(task: try store.pluginTask(id))
                    let notes = try store.body(of: id).notes
                    if action.target == .note, notes.indices.contains(noteIndex) {
                        context.note = .init(title: notes[noteIndex].title ?? "", text: notes[noteIndex].text)
                    }
                    return context
                case nil: throw ToddError(.notFound, "対象がありません")
                }
            }
            if let context { plugins.request = PluginActionRequest(plugin: plugin, action: action, context: context) }
        }
    }

    /// 完了のほかの画面を開いているか。入力の途中かもしれないので、外からの要求では閉じない。
    var isShowingOtherSheet: Bool { newTask != nil || startRequest != nil || grillRequest != nil || groupName != nil }

    /// CLIが頼んだ完了の画面を開く。
    func openRequestedCompletion() async {
        guard !isShowingOtherSheet, completion?.isRunning != true, let id = await attempt({ try $0.takeCompletionRequest() }) ?? nil else { return }
        await refresh()
        NSApp?.activate()
        guard let item = snapshot?[id] else { return }
        select(.task(id))
        if completion?.item.id != id {
            completion = nil
            complete(item)
        }
    }

    func confirmOutput(_ output: WorkOutput, in task: String) { run { _ = try $0.confirmOutput(task, url: output.url) } }

    /// 作業のAIが全員、完了を宣言したか
    func isCandidate(_ item: TaskItem) -> Bool { CompletionStatus(item, tabs: chat.tabs, sessions: chat.sessions, pulls: [:]).isCandidate }

    func toggleSelectedTask() {
        guard let item = selectedTask else { return }
        item.isDone ? reopen(item.id) : complete(item)
    }

    // MARK: 作業場

    /// 通知から、タスクとチャットのタブを表示する。タブがもうなければ、タスクだけを表示する。
    func openChat(_ id: String, of task: String?) {
        NSApp?.activate()
        if let task, snapshot?[task] != nil { select(.task(task)) }
        chat.select(id)
    }

    /// タスクの作業場。リポジトリを使わないフォルダは `nil` で表す。
    func places(of item: TaskItem) -> [String?] {
        let hasFolder = item.workspaces.contains { $0.folder != nil } || chat.workTab(of: item.id, repository: nil) != nil
            || chat.workspaces[item.id]?.contains { $0.repository == nil } == true
        return item.workspaces.repositories + (hasFolder ? [nil] : [])
    }

    /// 作業する場所を尋ねる。`only` があれば、その場所だけを選んでおく。
    func requestStart(_ item: TaskItem, only: String?? = nil) {
        let local = chat.workspaces[item.id] ?? []
        var rows = item.workspaces.compactMap { entry in
            entry.repository.map { repository in
                let worktree = local.first { $0.repository == repository }?.path
                return StartRequest.Row(
                    repository: repository, branch: entry.branch ?? "", isChecked: only == nil || only == .some(repository), worktree: worktree,
                    isBranchFixed: entry.worktree != nil, isStarted: isRunning(item.id, repository)
                )
            }
        }
        // サブタスクは、親と同じリポジトリで行うことが多い。ブランチは分ける。
        if item.workspaces.isEmpty, let parent = item.parent.flatMap({ snapshot?[$0] }) {
            rows = parent.workspaces.repositories.map { StartRequest.Row(repository: $0) }
        }
        let folder = local.first { $0.repository == nil }?.path
        let usesFolder = only.map { $0 == nil } ?? (rows.isEmpty && places(of: item).contains(nil))
        // 止まった作業をやり直すときは、前と同じAIを選んでおく。
        let last = only.flatMap { chat.workTab(of: item.id, repository: $0)?.agent }
        startRequest = StartRequest(item: item, rows: rows, folder: folder, usesFolder: usesFolder, agent: last ?? agent)
    }

    /// AIが止まった作業は、もう一度始められるようにする。
    private func isRunning(_ task: String, _ repository: String?) -> Bool {
        chat.workTab(of: task, repository: repository).map { chat.stopped[$0.id] == nil } ?? false
    }

    /// 選んだ場所を記録してから始める。`repositories` が `nil` なら、タスク用のフォルダを使う。
    /// `model` と `effort` が `nil` なら、AI自身の設定に従う。
    func startWork(_ item: TaskItem, repositories: [(repository: String, branch: String?)]?, agent: ChatAgent, model: String?, effort: String?) {
        Task {
            // AIが最新の本文を読めるように、先に保存する。
            await editor.flush()
            let recorded: Void? = await attempt { store in
                for (repository, branch) in repositories ?? [] { try store.setWorkspace(item.id, repository: repository, branch: branch) }
            }
            await refresh()
            guard recorded != nil else { return }
            for repository in repositories.map({ $0.map { Optional($0.repository) } }) ?? [nil] {
                chat.startWork(item.id, repository: repository, agent: agent, model: model, effort: effort)
            }
        }
    }

    /// 詳細のボタンで送れるグループ。Draftのタスクだけが対象になる。
    ///
    /// サブタスクは親と同じグループに表示され、単独で送ると親から外れるため、含めない。
    func sendTargets(for item: TaskItem) -> [GroupDefinition] {
        guard let snapshot, !item.isDone, item.parent == nil, snapshot.group(of: item) == .builtIn(.draft) else { return [] }
        return [BuiltInGroup.today, .tomorrow, .later].compactMap { target in
            snapshot.configuration.groups.first { $0.id == .builtIn(target) }
        }
    }

    func send(_ id: String, to group: GroupID) { run { _ = try $0.move(id, to: .group(group)) } }

    func perform(_ plan: DropPlan, moving id: String) {
        let destination: TaskStore.Destination
        switch plan.destination {
        case .group(let group): destination = .group(group)
        case .parent(let parent): destination = .parent(parent)
        case .trash: return delete(id)
        }
        let position: TaskStore.Position = switch plan.position {
        case .last: .last
        case .before(let target): .before(target)
        }
        let restores = plan.restores
        Task {
            await attempt { store in
                if restores { try store.restore(id) }
                _ = try store.move(id, to: destination, at: position)
            }
            await refresh()
            if restores, snapshot?[id] != nil { select(.task(id)) }
        }
    }

    func delete(_ id: String) {
        Task {
            // 編集中の内容も一緒にゴミ箱へ入るように、先に保存する。
            await editor.flush()
            await attempt { try $0.delete(id) }
            await refresh()
        }
    }

    func restore(_ id: String) {
        Task {
            await attempt { _ = try $0.restore(id) }
            await refresh()
            if snapshot?[id] != nil { select(.task(id)) }
        }
    }

    /// 確認を済ませたものを完全に消す。片付けられずに残したものは、理由を出す。
    func purge(_ request: PurgeRequest) {
        let items = switch request {
        case .task(let task): [task.item]
        case .all: deletedTasks.map(\.item)
        }
        Task {
            let report = await chat.purge(items)
            await refresh()
            guard let kept = report?.kept, !kept.isEmpty else { return }
            errorMessage = kept.map { "「\($0.item.title)」は残しました。\($0.reason)" }.joined(separator: "\n")
        }
    }

    /// 期限の過ぎたタスクを消す。片付けられないものは、知らせずに次の確認に回す。
    func purgeExpired() async {
        guard let expired = await attempt({ try $0.expiredTasks() }), !expired.isEmpty else { return }
        _ = await chat.purge(expired.map(\.item))
        await refresh()
    }

    func saveGroup(_ group: GroupDefinition?, name: String) {
        run { store in
            if let group { try store.renameGroup(group.id, to: name) } else { try store.addGroup(name: name) }
        }
    }

    func deleteGroup(_ id: GroupID) { run { try $0.deleteGroup(id) } }

    func typeDefinition(_ id: String) -> TypeDefinition {
        let types = snapshot?.configuration.types ?? TypeDefinition.builtIn
        return types.first { $0.id == id } ?? types.first { $0.id == TypeDefinition.other }!
    }

    func run(_ work: @escaping @Sendable (TaskStore) throws -> Void) {
        Task {
            await attempt(work)
            await refresh()
        }
    }

    @discardableResult
    func attempt<Value: Sendable>(_ work: @escaping @Sendable (TaskStore) throws -> Value) async -> Value? {
        do {
            return try await service.perform(work)
        } catch {
            report(error)
            return nil
        }
    }

    func report(_ error: any Error) {
        errorMessage = (error as? ToddError)?.message ?? error.localizedDescription
    }

    /// 本文のリンクを開く。外部のURLを開く処理は、必ずここを通す。
    func openLink(_ url: URL) {
        guard ExternalLink.isAllowed(url) else {
            errorMessage = "安全のため、この種類のリンクは開きません: \(url.absoluteString)"
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// 本文のリンクが指す添付ファイルを開く。実行できる形式は、開かずにFinderで示す。
    func openAttachment(_ link: String) {
        do {
            let url = try paths.attachment(at: link)
            if Attachment.opensDirectly(url) { NSWorkspace.shared.open(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        } catch {
            report(error)
        }
    }
}
