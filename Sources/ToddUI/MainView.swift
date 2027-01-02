import AppKit
import SwiftUI
import ToddCore

public struct MainView: View {
    @Bindable var model: AppModel

    @State private var columns = NavigationSplitViewVisibility.all
    @Environment(\.controlActiveState) private var activeState

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView(model: model)
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 200, ideal: 280, max: 480)
        } detail: {
            // タイトルバーの帯を出さず、詳細をウィンドウの上端から表示する。
            // サイドバーを隠している間は、左上のウィンドウボタンと重なるので帯の高さを空ける。
            SidePaneLayout(isPresented: model.showsTimeline) {
                BottomPaneLayout {
                    DetailView(model: model).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(model.appearance.textStyle)
                        .background(Color(nsColor: model.appearance.background))
                } bottom: {
                    ChatView(model: model)
                }
            } side: {
                TimelineView(model: model) { model.showTimeline(false) }
            }
            .ignoresSafeArea(.container, edges: columns == .detailOnly ? [] : .top)
        }
        .toolbar(removing: .title)
        .sheet(item: $model.newTask) { NewTaskSheet(model: model, request: $0) }
        .sheet(item: $model.startRequest) { StartSheet(model: model, request: $0) }
        .sheet(item: $model.grillRequest) { GrillSheet(model: model, item: $0) }
        .sheet(item: $model.groupName) { GroupNameSheet(model: model, request: $0) }
        .sheet(item: $model.completion) { CompletionSheet(model: model, review: $0) }
        .sheet(item: Binding { model.plugins.request } set: { model.plugins.request = $0 }) { PluginActionSheet(model: model, request: $0) }
        .onChange(of: model.isShowingOtherSheet) { if !model.isShowingOtherSheet { Task { await model.openRequestedCompletion() } } }
        .alert(
            "完全に削除しますか？",
            isPresented: Binding(get: { model.pendingPurge != nil }, set: { if !$0 { model.pendingPurge = nil } }),
            presenting: model.pendingPurge
        ) { request in
            Button("完全に削除", role: .destructive) { model.purge(request) }
            Button("キャンセル", role: .cancel) {}
        } message: { request in
            switch request {
            case .task(let task): Text("「\(task.item.title)」と、ゴミ箱にあるそのサブタスクを消します。worktreeも削除します。元に戻せません。")
            case .all: Text("ゴミ箱のタスクをすべて消します。worktreeも削除します。元に戻せません。")
            }
        }
        .errorAlert(model, inSettings: false)
        .tint(model.appearance.accentColor.map(Color.init(nsColor:)))
        .onChange(of: model.appearance, initial: true) {
            NSApp?.appearance = model.appearance.systemAppearance
            model.editor.appearance = model.appearance
        }
        .onChange(of: activeState, initial: true) { if activeState == .key { model.isSettingsActive = false } }
    }
}

extension View {
    /// 操作の失敗を、操作したウィンドウに出す。
    func errorAlert(_ model: AppModel, inSettings: Bool) -> some View {
        alert(
            "操作を完了できませんでした",
            isPresented: Binding { model.errorMessage != nil && model.showsErrorInSettings == inSettings } set: { if !$0 { model.errorMessage = nil } },
            presenting: model.errorMessage
        ) { _ in
            Button("OK") {}
        } message: { Text($0) }
    }
}

/// 左右に分け、右の幅を覚えておく。ウィンドウの大きさを変えたときは、左が伸び縮みする。
private struct SidePaneLayout<Main: View, Side: View>: View {
    let isPresented: Bool
    @ViewBuilder let main: Main
    @ViewBuilder let side: Side
    @AppStorage("timelineWidth") private var width = 320.0
    @State private var widthAtStart: Double?

    var body: some View {
        GeometryReader { geometry in
            let limit = max(220, geometry.size.width - 300)
            let current = min(max(width, 220), limit)
            HStack(spacing: 0) {
                main.frame(width: isPresented ? max(0, geometry.size.width - current) : geometry.size.width).clipped()
                if isPresented {
                    // 中身が欄より広いと、はみ出した背景が左の欄の端を覆い、そこまでスクロールしても見えなくなる。
                    side.frame(width: current).clipped()
                        .overlay(alignment: .leading) {
                            Divider().overlay {
                                Color.clear.frame(width: 9).contentShape(.rect)
                                    .pointerStyle(.columnResize)
                                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                                        let start = widthAtStart ?? current
                                        widthAtStart = start
                                        width = min(max(start - drag.translation.width, 220), limit)
                                    }.onEnded { _ in widthAtStart = nil })
                            }
                        }
                }
            }
        }
    }
}

/// 上下に分け、下の高さを覚えておく。ウィンドウの大きさを変えたときは、上が伸び縮みする。
private struct BottomPaneLayout<Top: View, Bottom: View>: View {
    @ViewBuilder let top: Top
    @ViewBuilder let bottom: Bottom
    @AppStorage("chatHeight") private var height = 340.0
    @State private var heightAtStart: Double?

    var body: some View {
        GeometryReader { geometry in
            let limit = max(120, geometry.size.height - 180)
            let current = min(max(height, 120), limit)
            VStack(spacing: 0) {
                top.frame(height: max(0, geometry.size.height - current)).clipped()
                bottom.frame(height: current, alignment: .top)
                    .overlay(alignment: .top) {
                        // 線は細くてつかみにくいので、上下に広げた範囲でドラッグを受ける。
                        Divider().overlay {
                            Color.clear.frame(height: 9).contentShape(.rect)
                                .pointerStyle(.rowResize)
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                                    let start = heightAtStart ?? current
                                    heightAtStart = start
                                    height = min(max(start - drag.translation.height, 120), limit)
                                }.onEnded { _ in heightAtStart = nil })
                        }
                    }
            }
        }
    }
}

private struct SidebarView: View {
    let model: AppModel

    var body: some View {
        TaskOutlineView(model: model, tree: model.tree, trash: model.trash, selection: model.selection, collapsed: model.collapsedRows, drafts: model.chat.draftStates, working: model.chat.workingTasks, badges: model.plugins.badges, appearance: model.appearance)
            .background { if let sidebar { sidebar.ignoresSafeArea() } }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                    HStack(spacing: 12) {
                        Button("タスクを追加", systemImage: "plus") { model.newTask = NewTaskRequest() }
                            .help("タスクを追加")
                        Button("再チェック", systemImage: "arrow.clockwise") { Task { await model.recheck() } }
                            .help("タスクの状態を再チェック")
                        Spacer()
                        if !model.problems.isEmpty { ProblemsButton(problems: model.problems) }
                        if !model.showsTimeline {
                            Button("タイムラインを表示", systemImage: "sidebar.right") { model.showTimeline(true) }
                                .help("タイムラインを表示")
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .padding(10)
                }
                .background(sidebar.map(AnyShapeStyle.init) ?? AnyShapeStyle(.bar))
            }
    }

    private var sidebar: Color? { model.appearance.sidebar.map(Color.init(nsColor:)) }
}

private struct ProblemsButton: View {
    let problems: [FileProblem]
    @State private var isPresented = false

    var body: some View {
        Button("ファイルの問題", systemImage: "exclamationmark.triangle") { isPresented = true }
            .help("読み取れないファイルや競合コピーがあります")
            .popover(isPresented: $isPresented) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(problems, id: \.file) { problem in
                        VStack(alignment: .leading) {
                            Text(problem.message)
                            Text(problem.file).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                .padding()
            }
    }
}

private struct DetailView: View {
    let model: AppModel

    var body: some View {
        if let item = model.selectedTask {
            VStack(alignment: .leading, spacing: 0) {
                TaskHeader(model: model, item: item).id(item.id)
                if let state = model.chat.draftStates[item.id] { DraftStatus(model: model, item: item, state: state) }
                TaskActions(model: model, item: item)
                TaskDetailView(model: model, item: item)
            }
        } else if let task = model.selectedDeletedTask {
            TrashedTaskView(model: model, task: task)
        } else if case .daily(let date) = model.document(for: model.selection) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Daily Note \(date.description)").font(.title2.bold()).padding([.horizontal, .top], 20)
                NotePane(model: model, pane: model.editor.daily)
            }
        } else {
            ContentUnavailableView("タスクを選択してください", systemImage: "checklist")
        }
    }
}

/// ゴミ箱のタスク。読むことと、元に戻すか完全に消すことだけができる。
private struct TrashedTaskView: View {
    let model: AppModel
    let task: DeletedTask

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.item.title).font(.title2.bold()).textSelection(.enabled)
                if let date = task.deletedAt {
                    Text("削除日時: \(date.formatted(date: .numeric, time: .shortened))").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 10)
            ScrollView {
                // 削除したタスクの本文は、リンクや装飾にせず、書かれたまま出す。
                Text(verbatim: task.body.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
            Divider()
            HStack {
                Button("元に戻す", systemImage: "arrow.uturn.backward") { model.restore(task.id) }
                Button("完全に削除", systemImage: "trash") { model.pendingPurge = .task(task) }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DraftStatus: View {
    let model: AppModel
    let item: TaskItem
    let state: ChatController.DraftState

    var body: some View {
        HStack(spacing: 8) {
            switch state {
            case .running:
                if let tab = model.chat.draftTab(of: item.id), tab.needsPermission || model.chat.isWaitingToStart(tab) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(Color(nsColor: model.appearance.attention))
                    Text("AIが確認を待っています")
                } else {
                    ProgressView().controlSize(.small)
                    Text("AIが作成中")
                }
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: model.appearance.attention))
                Text("AIによる作成に失敗しました")
                Button("やり直す") { model.retryDraft(item.id) }
            }
            if let tab = model.chat.draftTab(of: item.id) {
                Button("チャットを表示") { model.chat.select(tab.id) }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}

private struct TaskHeader: View {
    let model: AppModel
    let item: TaskItem
    @State private var title = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            heading
            WorkSummary(model: model, item: item)
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .onAppear { title = item.title }
        .onDisappear(perform: commit)
        .onChange(of: isFocused) { if !isFocused { commit() } }
        .onChange(of: item.title) { old, new in
            // 入力の途中でなければ、ほかで変わったタイトルに合わせる。
            if !isFocused || title == old { title = new }
        }
    }

    private var heading: some View {
        HStack(spacing: 10) {
            let type = model.typeDefinition(item.type)
            Menu {
                ForEach(model.snapshot?.configuration.types ?? [], id: \.id) { type in
                    Button(type.name, systemImage: type.icon) { model.setType(item.id, type.id) }
                }
            } label: {
                Image(systemName: type.icon)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("種類: \(type.name)")

            TextField("タイトル", text: $title)
                .textFieldStyle(.plain)
                .font(.title2.bold())
                .focused($isFocused)
                .onSubmit(commit)
        }
    }

    private func commit() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            title = item.title
        } else if trimmed != item.title {
            model.rename(item.id, to: trimmed)
        }
    }
}

private struct TaskActions: View {
    let model: AppModel
    let item: TaskItem

    var body: some View {
        let targets = model.sendTargets(for: item)
        ScrollView(.horizontal) {
            HStack {
                if item.isDone {
                    Button("Reopen", systemImage: "arrow.uturn.backward") { model.reopen(item.id) }.help("完了を取り消す")
                } else if targets.isEmpty {
                    Button("Done", systemImage: "checkmark") { model.complete(item) }
                        .foregroundStyle(model.isCandidate(item) ? AnyShapeStyle(Color(nsColor: model.appearance.attention)) : AnyShapeStyle(.primary))
                        .help("PRや成果物を確かめて、タスクを完了にする")
                } else {
                    ForEach(targets, id: \.id) { group in
                        Button(group.name, systemImage: "arrow.right") { model.send(item.id, to: group.id) }
                            .help("\(group.name)に移す")
                    }
                }
                if !item.isDone {
                    Button("Grill", systemImage: "flame") { model.requestGrill(item) }
                        .help("AIの質問に答えて、方針と完了条件を詰める")
                        .disabled(model.chat.unavailable != nil)
                }
                WorkActions(model: model, item: item)
                ForEach(model.plugins.actions(.task, task: item.id), id: \.action.id) { plugin, action in
                    Button { model.requestPlugin(plugin, action) } label: { PluginActionLabel(plugin: plugin, action: action) }
                        .help(plugin.name)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .scrollIndicators(.never)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct NewTaskSheet: View {
    let model: AppModel
    let request: NewTaskRequest
    @State private var title = ""
    @State private var options = AgentOptions()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading).font(.headline)
            if let entry = request.entry, let id = entry.sourceTaskID {
                Label(model.snapshot?[id]?.title ?? entry.title, systemImage: TimelineEntry.taskSymbol)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            } else if let entry = request.entry, let url = entry.url {
                Label(url, systemImage: "link").font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            TextField(request.entry == nil ? "タイトル" : "タイトル(任意)", text: $title).onSubmit { if canCreate { create() } }
            AgentPickers(
                options: $options,
                standard: request.entry == nil
                    ? "Grillで使います。「既定」では、Claude Codeの settings.json に従います。"
                    : "「既定」では、GrillはClaude Codeの settings.json に従い、AIでの作成は\(AgentCommand.defaultModel.capitalized)の\(AgentCommand.defaultEffort)を使います。"
            ).disabled(isChatUnavailable)
            HStack {
                Button("Grill", systemImage: "flame") { add(.grill) }
                    .help("タスクを作り、AIの質問に答えて内容を詰める")
                    .disabled(isChatUnavailable)
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(usesAI ? "AIで作成" : "作成", action: create).keyboardShortcut(.defaultAction).disabled(!canCreate)
            }
        }
        .padding(20)
        .frame(width: 540)
        .onAppear { (title, options.agent) = (request.entry?.title ?? "", model.agent) }
    }

    private var isChatUnavailable: Bool { model.chat.unavailable != nil }
    private var heading: String {
        if let parent = request.parent { return "「\(parent.title)」のサブタスクを追加" }
        return request.entry == nil ? "タスクを追加" : "タイムライン項目からタスクを追加"
    }
    /// タイムライン項目からは、AIが項目をもとに題名などを整える。
    private var usesAI: Bool { request.entry != nil && !isChatUnavailable }
    private var canCreate: Bool { !title.allSatisfy(\.isWhitespace) || request.entry != nil }
    private func create() { add(usesAI ? .draft : .none) }

    private func add(_ assist: AppModel.Assist) {
        model.addTask(title: title, parent: request.parent?.id, from: request.entry, assist: assist, options: options)
        dismiss()
    }
}

struct GroupNameSheet: View {
    let model: AppModel
    let request: GroupNameRequest
    @State private var name = ""

    var body: some View {
        NameSheet(
            heading: request.group == nil ? "グループを追加" : "グループの名前を変更",
            prompt: "名前", action: request.group == nil ? "追加" : "変更", name: $name
        ) {
            model.saveGroup(request.group, name: name)
        }
        .onAppear { name = request.group?.name ?? "" }
    }
}

private struct NameSheet: View {
    let heading: String
    let prompt: String
    let action: String
    @Binding var name: String
    let submit: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(heading).font(.headline)
            TextField(prompt, text: $name).onSubmit(perform)
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, action: perform).keyboardShortcut(.defaultAction).disabled(isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var isEmpty: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func perform() {
        guard !isEmpty else { return }
        submit()
        dismiss()
    }
}

public struct TaskMenu: Commands {
    let model: AppModel?

    public init(model: AppModel?) {
        self.model = model
    }

    private var hasNote: Bool { model?.editor.document != nil }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新しいタスク…") { model?.newTask = NewTaskRequest() }.keyboardShortcut("n")
            Button("新しいチャット") { model.map { $0.chat.open(agent: $0.agent) } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model?.chat.unavailable != nil)
            Button("新しいグループ…") { model?.groupName = GroupNameRequest() }
        }
        CommandGroup(replacing: .saveItem) {
            Button("保存") { Task { await model?.editor.flush() } }.keyboardShortcut("s")
        }
        SidebarCommands()
        CommandGroup(after: .sidebar) {
            Button(model?.showsTimeline != false ? "タイムラインを隠す" : "タイムラインを表示") { model.map { $0.showTimeline(!$0.showsTimeline) } }
                .keyboardShortcut("t", modifiers: [.command, .option])
            Button("タイムラインを更新") { model?.timeline.refresh() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(model?.showsTimeline != true || model?.timeline.canRefresh != true)
            Divider()
            Button(model?.editor.isReading == true ? "Noteを編集" : "Noteを表示") { model?.editor.toggleReading() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!hasNote || model?.noteWindows.front != nil)
            Button("Noteを別のウィンドウで開く") { model?.openNoteWindow() }
                .disabled(!hasNote || model?.noteWindows.front != nil)
            // Noteのウィンドウだけで使う。
            Group {
                Button("拡大") { model?.noteWindows.front?.zoom(by: 1) }.keyboardShortcut("+")
                Button("縮小") { model?.noteWindows.front?.zoom(by: -1) }.keyboardShortcut("-")
                Button("実際のサイズ") { model?.noteWindows.front?.display.resetZoom() }.keyboardShortcut("0")
            }
            .disabled(model?.noteWindows.front == nil)
        }
        CommandMenu("タスク") {
            Button(model?.selectedTask?.isDone == true ? "完了を取り消す" : "完了にする…") { model?.toggleSelectedTask() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model?.selectedTask == nil)
            Button("見出しをすべて開閉") { model?.toggleAllSections() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("再チェック") { Task { await model?.recheck() } }.keyboardShortcut("r")
            Divider()
            Button(model?.repositories.isUpdating == true ? "リポジトリの索引を更新中…" : "リポジトリの索引を更新") {
                Task { await model?.repositories.update() }
            }
            .disabled(model?.repositories.isUpdating != false)
        }
    }
}
