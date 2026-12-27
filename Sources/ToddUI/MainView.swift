import AppKit
import SwiftUI
import ToddCore

public struct MainView: View {
    @Bindable var model: AppModel

    @State private var columns = NavigationSplitViewVisibility.all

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
            DetailView(model: model)
                .ignoresSafeArea(.container, edges: columns == .detailOnly ? [] : .top)
        }
        .toolbar(removing: .title)
        .sheet(item: $model.newTask) { NewTaskSheet(model: model, request: $0) }
        .sheet(item: $model.groupName) { GroupNameSheet(model: model, request: $0) }
        .alert(
            "未完了のサブタスクがあります",
            isPresented: Binding(get: { model.pendingCompletion != nil }, set: { if !$0 { model.pendingCompletion = nil } }),
            presenting: model.pendingCompletion
        ) { item in
            Button("まとめて完了にする") { model.complete(item.id, includingSubtasks: true) }
            Button("キャンセル", role: .cancel) {}
        } message: { item in
            Text("「\(item.title)」のサブタスクも、すべて完了にしますか？")
        }
        .alert(
            "操作を完了できませんでした",
            isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }),
            presenting: model.errorMessage
        ) { _ in
            Button("OK") {}
        } message: { Text($0) }
    }
}

private struct SidebarView: View {
    let model: AppModel

    var body: some View {
        TaskOutlineView(model: model, tree: model.tree, selection: model.selection)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                    HStack(spacing: 12) {
                        Button("タスクを追加", systemImage: "plus") { model.newTask = NewTaskRequest() }
                            .help("タスクを追加")
                        Button("再チェック", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                            .help("タスクの状態を再チェック")
                        Spacer()
                        if !model.problems.isEmpty { ProblemsButton(problems: model.problems) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .padding(10)
                }
                .background(.bar)
            }
    }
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
                if model.editor.canFold { FoldingButton(editor: model.editor) }
                EditorView(editor: model.editor)
                Divider()
                TaskActions(model: model, item: item)
            }
        } else if case .daily(let date) = model.document(for: model.selection) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Daily Note \(date.description)").font(.title2.bold()).padding([.horizontal, .top], 20)
                EditorView(editor: model.editor)
            }
        } else {
            ContentUnavailableView("タスクを選択してください", systemImage: "checklist")
        }
    }
}

private struct EditorView: NSViewRepresentable {
    let editor: EditorController

    func makeNSView(context: Context) -> NSScrollView { editor.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}

private struct FoldingButton: View {
    @Bindable var editor: EditorController

    var body: some View {
        Button {
            editor.isFolded.toggle()
        } label: {
            Label("固定項目", systemImage: editor.isFolded ? "chevron.right" : "chevron.down")
                .font(.callout).foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .help(editor.isFolded ? "背景からログまでを表示" : "背景からログまでを隠す")
    }
}

private struct TaskHeader: View {
    let model: AppModel
    let item: TaskItem
    @State private var title = ""
    @FocusState private var isFocused: Bool

    var body: some View {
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

            if let state = item.waiting {
                Label(state.label, systemImage: state.symbol).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .onAppear { title = item.title }
        .onDisappear(perform: commit)
        .onChange(of: isFocused) { if !isFocused { commit() } }
        .onChange(of: item.title) { old, new in
            // 入力の途中でなければ、ほかで変わったタイトルに合わせる。
            if !isFocused || title == old { title = new }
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
                    Button("完了を取り消す", systemImage: "arrow.uturn.backward") { model.reopen(item.id) }
                } else if targets.isEmpty {
                    Button("Done", systemImage: "checkmark") { model.complete(item) }
                } else {
                    ForEach(targets, id: \.id) { group in
                        Button(group.name, systemImage: "arrow.right") { model.send(item.id, to: group.id) }
                            .help("\(group.name)に移す")
                    }
                }
                ForEach(Array(model.editor.referenceLinks.enumerated()), id: \.offset) { _, link in
                    Button("Open \(link.title)", systemImage: "arrow.up.forward.square") { model.openLink(link.url) }
                        .help(link.url.absoluteString)
                }
            }
            .padding(12)
        }
        .scrollIndicators(.never)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct NewTaskSheet: View {
    let model: AppModel
    let request: NewTaskRequest
    @State private var title = ""

    var body: some View {
        NameSheet(
            heading: request.parent.map { "「\($0.title)」のサブタスクを追加" } ?? "タスクを追加",
            prompt: "タイトル", action: "作成", name: $title
        ) {
            model.addTask(title: title, parent: request.parent?.id)
        }
    }
}

private struct GroupNameSheet: View {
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

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新しいタスク…") { model?.newTask = NewTaskRequest() }.keyboardShortcut("n")
            Button("新しいグループ…") { model?.groupName = GroupNameRequest() }
        }
        SidebarCommands()
        CommandMenu("タスク") {
            Button(model?.selectedTask?.isDone == true ? "完了を取り消す" : "完了にする") { model?.toggleSelectedTask() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model?.selectedTask == nil)
            Button("固定項目の開閉") { model?.editor.isFolded.toggle() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(model?.editor.canFold != true)
            Button("再チェック") { Task { await model?.refresh() } }.keyboardShortcut("r")
            Divider()
            Menu("削除したタスクを戻す") {
                ForEach((model?.deletedTasks ?? []).reversed()) { item in
                    Button(item.title) { model?.restore(item.id) }
                }
            }
            .disabled(model?.deletedTasks.isEmpty != false)
        }
    }
}
