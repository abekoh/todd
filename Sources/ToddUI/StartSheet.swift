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
    @State private var agent = ChatAgent.claude
    /// `nil` なら、Claude Codeの設定に従う。
    @State private var modelName: String?
    @State private var effort: String?
    /// 取得してよいか確認しているリポジトリ
    @State private var cloning: String?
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
                    ?? "~/workspaces にタスク用のフォルダを作り、\(agent.name)に作業を依頼します。")
            } else {
                repositoryRows
            }
            agentPickers
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    let isClaude = agent == .claude
                    model.startWork(
                        request.item, repositories: usesFolder ? nil : checked.map { ($0.repository, branch($0)) },
                        agent: agent, model: isClaude ? modelName : nil, effort: isClaude ? effort : nil
                    )
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canStart)
            }
        }
        .padding(20)
        .frame(width: 580)
        .onAppear { (usesFolder, rows, agent) = (request.usesFolder, request.rows, request.agent) }
        .task { await repositories.load() }
        .alert(
            "リポジトリを取得しますか?", isPresented: Binding { cloning != nil } set: { if !$0 { cloning = nil } },
            presenting: cloning.map { ($0, repositories.url(of: $0)) }
        ) { repository, url in
            Button("取得") { Task { await repositories.clone(repository, from: url) } }
            Button("キャンセル", role: .cancel) {}
        } message: { _, url in
            Text("次のURLから、ghqのフォルダに取得します。\n\n\(url)")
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
                    Button("外す", systemImage: "minus.circle") { rows.removeAll { $0.id == row.id } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("この一覧から外す")
                        // 記録してあるものは、始めないならチェックを外すだけでよい。
                        .disabled(request.rows.contains { $0.id == row.id && ($0.isBranchFixed || $0.isStarted) })
                }
                status(row).font(.callout).foregroundStyle(.secondary).padding(.leading, 20)
            }
        }
        Menu("リポジトリを追加", systemImage: "plus") {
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
        note("originの既定ブランチから新しいブランチとworktreeを作り、リポジトリごとに\(agent.name)を起動します。リポジトリのhookと、リポジトリにあるAIの設定も使われます。")
    }

    @ViewBuilder private func status(_ row: StartRequest.Row) -> some View {
        if row.isStarted {
            Text("作業のタブがあります")
        } else if repositories.cloning.contains(row.repository) {
            HStack { ProgressView().controlSize(.small); Text("取得しています") }
        } else if repositories.isLoaded, repositories.error == nil, !repositories.isLocal(row.repository) {
            HStack {
                Label("このMacにありません", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button("取得…") { cloning = row.repository }.controlSize(.small)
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

    private var agentPickers: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("AI", selection: $agent) {
                    ForEach(ChatAgent.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                if agent == .claude {
                    Picker("モデル", selection: $modelName) {
                        Text("既定").tag(String?.none)
                        Divider()
                        ForEach(["haiku", "sonnet", "opus", "fable"], id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                    }
                    Picker("effort", selection: $effort) {
                        Text("既定").tag(String?.none)
                        Divider()
                        ForEach(AgentCommand.efforts, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                }
            }
            .fixedSize()
            note(agent == .claude ? "「既定」では、Claude Codeの settings.json に従います。" : "モデルとeffortは、Codexの設定に従います。")
        }
    }
}
