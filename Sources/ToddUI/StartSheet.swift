import AppKit
import SwiftUI
import ToddCore

struct StartRequest: Identifiable {
    let item: TaskItem
    /// 最初に入れておくリポジトリ。タスクか親タスクに書かれていて、オーナーがこのMacで使ったことのある場所
    let repository: String?
    /// タスクに書かれているが、このMacではまだ使っていない場所。AIや別の端末が書いた可能性があるので、欄には入れない。
    var suggestion: String?
    /// すでにある作業場。場所は選び直せない。
    var workspace: Workspace?
    var id: String { item.id }
}

/// 作業場を作る前に、使うリポジトリをオーナーに確かめる。
struct StartSheet: View {
    let model: AppModel
    let request: StartRequest
    @State private var usesRepository = true
    @State private var path = ""
    @State private var modelName = AgentCommand.defaultModel
    @State private var effort = AgentCommand.defaultEffort
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("「\(request.item.title)」の作業を始める").font(.headline)
            if let workspace = request.workspace {
                Text("前の作業場を使います: \(RepositoryApprovals.abbreviate(workspace.path))")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                location
            }
            if model.agent == .claude { modelPickers }
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    let isClaude = model.agent == .claude
                    model.startWork(
                        request.item, repository: usesRepository ? path : nil, model: isClaude ? modelName : nil, effort: isClaude ? effort : nil
                    )
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(request.workspace == nil && usesRepository && !isRepository)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { path = request.repository ?? "" }
    }

    @ViewBuilder private var location: some View {
        Picker("作業する場所", selection: $usesRepository) {
            Text("Gitリポジトリのworktree").tag(true)
            Text("タスク用のフォルダ").tag(false)
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        if usesRepository {
            HStack {
                TextField("リポジトリの場所", text: $path)
                Button("選択…", action: choose)
            }
            if let suggestion = request.suggestion, path != suggestion {
                VStack(alignment: .leading, spacing: 4) {
                    Label("タスクに書かれている場所は、このMacではまだ使っていません", systemImage: "hand.raised.fill")
                    HStack {
                        Text(Plugin.visible(suggestion)).font(.callout.monospaced()).textSelection(.enabled).lineLimit(3)
                        Button("この場所を使う") { path = suggestion }.controlSize(.small)
                    }
                }
                .font(.callout)
            }
            if !path.isEmpty, !isRepository {
                Label("Gitリポジトリが見つかりません", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            Text("新しいブランチとworktreeを作り、\(model.agent.name)に作業を依頼します。リポジトリのhookと、リポジトリにあるAIの設定も使われます。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("データのフォルダの中にタスク用のフォルダを作り、\(model.agent.name)に作業を依頼します。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modelPickers: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("モデル", selection: $modelName) {
                    ForEach(["haiku", "sonnet", "opus", "fable"], id: \.self) { Text($0.capitalized).tag($0) }
                }
                Picker("effort", selection: $effort) {
                    ForEach(AgentCommand.efforts, id: \.self) { Text($0).tag($0) }
                }
            }
            .fixedSize()
            Text("設計の判断が要る作業や、広い範囲を変える作業では、上げてください。").font(.callout).foregroundStyle(.secondary)
        }
    }

    private var isRepository: Bool { !path.isEmpty && RepositoryApprovals.isRepository(RepositoryApprovals.expand(path)) }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "選択"
        if isRepository { panel.directoryURL = URL(filePath: RepositoryApprovals.expand(path)) }
        if panel.runModal() == .OK, let url = panel.url { path = RepositoryApprovals.abbreviate(url.path) }
    }
}
