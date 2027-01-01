import SwiftUI
import ToddCore

struct StartRequest: Identifiable {
    struct Row: Identifiable, Equatable {
        let repository: String
        var branch = ""
        var isChecked = true
        /// すでにあるworktree。ブランチは変えられない。
        var worktree: String?
        /// ほかのMacなどで作った記録があり、同じブランチで作り直すか
        var isBranchFixed = false
        /// AIがすでに作業しているか
        var isStarted = false
        var id: String { repository }
    }

    let item: TaskItem
    var rows: [Row]
    /// すでにある、タスク用のフォルダ
    var folder: String?
    var usesFolder: Bool
    /// 初めに選んでおくAI
    var agent: ChatAgent
    var id: String { item.id }
}

/// 作業場を作る前に、使うリポジトリとブランチをオーナーに確かめる。
struct StartSheet: View {
    let model: AppModel
    let request: StartRequest
    @State private var usesFolder = false
    @State private var rows: [StartRequest.Row] = []
    @State private var options = AgentOptions()
    /// 取得してよいか確認しているリポジトリ
    @State private var cloning: String?
    @State private var integrations: IntegrationStatus
    @Environment(\.dismiss) private var dismiss
    private var repositories: RepositoryController { model.repositories }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("「\(request.item.title)」の作業を始める").font(.headline)
            Picker("作業する場所", selection: $usesFolder) {
                Text("Gitリポジトリのworktree").tag(false)
                Text("タスク用のフォルダ").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if usesFolder {
                note(request.folder.map { "前のフォルダを使います: \(LocalPath.abbreviate($0))" }
                    ?? "~/workspaces にタスク用のフォルダを作り、\(options.agent.name)に作業を依頼します。")
            } else {
                repositoryRows
            }
            AgentPickers(options: $options)
            hookWarning
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(model.startLabel) {
                    model.startWork(
                        request.item, repositories: usesFolder ? nil : checked.map { ($0.repository, branch($0)) },
                        agent: options.agent, model: options.model, effort: options.effort
                    )
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canStart)
            }
        }
        .padding(20)
        .frame(width: 580)
        .onAppear { (usesFolder, rows, options.agent) = (request.usesFolder, request.rows, request.agent) }
        .task { await repositories.load() }
        .task { await integrations.load() }
        .alert(
            "リポジトリを取得しますか?", isPresented: Binding { cloning != nil } set: { if !$0 { cloning = nil } },
            presenting: cloning.map { ($0, repositories.url(of: $0)) }
        ) { repository, url in
            Button("Clone") { Task { await repositories.clone(repository, from: url) } }
            Button("Cancel", role: .cancel) {}
        } message: { _, url in
            Text("次のURLから、ghqのフォルダに取得します。\n\n\(url)")
        }
    }

    init(model: AppModel, request: StartRequest) {
        (self.model, self.request) = (model, request)
        _integrations = State(initialValue: IntegrationStatus(model))
    }

    /// hookがなくても作業はできるが、AIの状態の表示と会話の再開が働かない。
    @ViewBuilder private var hookWarning: some View {
        let needed: [Integrations.Item] = [.command, options.agent == .claude ? .claude : .codex] + (usesFolder ? [] : [.ignore])
        let missing = needed.filter { integrations.states[$0].map { $0 != .registered } ?? false }
        if !missing.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label(missing == [.ignore]
                    ? "作業場に置く \(Integrations.markerName) が、Gitの対象から外れていません。このままでは、コミットに混ざることがあります。"
                    : "\(options.agent.name)のhookが未登録です。このままでは、AIの状態を正しく表示できないことがあり、会話も再開できません。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Register") { Task { for item in missing { await integrations.change(item, isOn: true) } } }
                    SettingsLink { Text("Open Settings…") }
                }
                .controlSize(.small)
                if let error = integrations.error { Text(error).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            .font(.callout)
        }
    }

    private var checked: [StartRequest.Row] { rows.filter { $0.isChecked && !$0.isStarted } }
    private func branch(_ row: StartRequest.Row) -> String? {
        let branch = row.branch.trimmingCharacters(in: .whitespaces)
        return row.isBranchFixed ? nil : branch.isEmpty ? TaskWorkspace.standardBranch(for: request.item.id) : branch
    }
    private func isValid(_ row: StartRequest.Row) -> Bool { branch(row).map(TaskWorkspace.isValid(branch:)) ?? true }
    private var canStart: Bool {
        usesFolder || (!checked.isEmpty && checked.allSatisfy { isValid($0) && repositories.isLocal($0.repository) })
    }

    @ViewBuilder private var repositoryRows: some View {
        ForEach($rows) { $row in
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Toggle(isOn: $row.isChecked) { Text(row.repository).lineLimit(1).truncationMode(.middle) }
                        .disabled(row.isStarted)
                    Spacer()
                    TextField("ブランチ", text: $row.branch, prompt: Text(TaskWorkspace.standardBranch(for: request.item.id)))
                        .labelsHidden().frame(width: 200).disabled(row.isBranchFixed || row.isStarted)
                        .help("新しく作るブランチの名前。同じ名前があれば、その続きから始める")
                    Button("Remove", systemImage: "minus.circle") { rows.removeAll { $0.id == row.id } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("この一覧から外す")
                        // 記録してあるものは、始めないならチェックを外すだけでよい。
                        .disabled(request.rows.contains { $0.id == row.id && ($0.isBranchFixed || $0.isStarted) })
                }
                status(row).font(.callout).foregroundStyle(.secondary).padding(.leading, 20)
            }
        }
        Menu("Add Repository", systemImage: "plus") {
            ForEach(repositories.items.filter { item in !rows.contains { $0.id == item.id } }) { item in
                Button(item.id) {
                    // 1つの変更を複数のリポジトリで行うことが多いので、同じブランチ名を初めに入れる。
                    rows.append(.init(repository: item.id, branch: rows.first?.branch ?? ""))
                }
                .help(item.entry.summary ?? "")
            }
        }
        .fixedSize()
        if let error = repositories.error {
            Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
        }
        note("originの既定ブランチから新しいブランチとworktreeを作り、リポジトリごとに\(options.agent.name)を起動します。リポジトリのhookと、リポジトリにあるAIの設定も使われます。")
    }

    @ViewBuilder private func status(_ row: StartRequest.Row) -> some View {
        if row.isStarted {
            Text("すでに作業を始めています")
        } else if repositories.cloning.contains(row.repository) {
            HStack { ProgressView().controlSize(.small); Text("取得しています") }
        } else if repositories.isLoaded, repositories.error == nil, !repositories.isLocal(row.repository) {
            HStack {
                Label("このMacにありません", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button("Clone…") { cloning = row.repository }.controlSize(.small)
            }
        } else if !isValid(row) {
            Label("ブランチの名前に使えない文字があります", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        } else if let worktree = row.worktree {
            Text("前の作業場を使います: \(LocalPath.abbreviate(worktree))").lineLimit(1).truncationMode(.middle)
        } else if row.isBranchFixed {
            Text("このMacにworktreeがないため、同じブランチで作り直します")
        } else if let summary = repositories.entry(row.repository)?.summary {
            Text(summary).lineLimit(2)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
