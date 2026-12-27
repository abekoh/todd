import AppKit
import SwiftUI
import ToddCore

struct StartRequest: Identifiable {
    let item: TaskItem
    /// 最初に入れておくリポジトリ。タスクの設定か、親タスクの設定
    let repository: String?
    var id: String { item.id }
}

/// 作業場を作る前に、使うリポジトリをオーナーに確かめる。
struct StartSheet: View {
    let model: AppModel
    let request: StartRequest
    @State private var usesRepository = true
    @State private var path = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("「\(request.item.title)」の作業場を作る").font(.headline)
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
                if !path.isEmpty, !isRepository {
                    Label("Gitリポジトリが見つかりません", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
                Text("新しいブランチとworktreeを作り、\(model.agent.name)に作業を依頼します。リポジトリのhookと、リポジトリにあるAIの設定も使われます。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("データのフォルダの中にタスク用のフォルダを作り、\(model.agent.name)に作業を依頼します。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    model.startWorkspace(request.item, repository: usesRepository ? path : nil)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(usesRepository && !isRepository)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { path = request.repository ?? "" }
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
