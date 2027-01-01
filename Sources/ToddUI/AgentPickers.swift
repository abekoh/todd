import SwiftUI
import ToddCore

/// 始めるときに選ぶAI。`model` と `effort` が `nil` なら既定に従う。
struct AgentOptions: Equatable {
    var agent = ChatAgent.claude {
        // モデルの名前はAIごとに違う。
        didSet { if agent != oldValue { (model, effort) = (nil, nil) } }
    }
    var model: String?
    var effort: String?
}

struct AgentPickers: View {
    @Binding var options: AgentOptions
    /// Claude Codeでの「既定」の説明
    var standard = "「既定」では、Claude Codeの settings.json に従います。"
    @State private var codexModels: [CodexModel] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("AI", selection: $options.agent) {
                    ForEach(ChatAgent.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                if options.agent == .claude {
                    Picker("モデル", selection: $options.model) {
                        Text("既定").tag(String?.none)
                        Divider()
                        ForEach(["haiku", "sonnet", "opus", "fable"], id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                    }
                    effortPicker(AgentCommand.efforts)
                } else {
                    Picker("モデル", selection: $options.model) {
                        Text("既定").tag(String?.none)
                        Divider()
                        ForEach(codexModels) { Text($0.name).tag(Optional($0.slug)) }
                    }
                    effortPicker(CodexModel.efforts(of: options.model, in: codexModels))
                }
            }
            .fixedSize()
            Text(options.agent == .claude ? standard : "「既定」では、Codexの設定に従います。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: options.model) {
            guard options.agent == .codex, let effort = options.effort else { return }
            if !CodexModel.efforts(of: options.model, in: codexModels).contains(effort) { options.effort = nil }
        }
        .task(id: options.agent) {
            guard options.agent == .codex, codexModels.isEmpty else { return }
            let environment = await AgentEnvironment.shared.value
            codexModels = await Task.detached { CodexModel.load(environment: environment) }.value
        }
    }

    private func effortPicker(_ efforts: [String]) -> some View {
        Picker("effort", selection: $options.effort) {
            Text("既定").tag(String?.none)
            Divider()
            ForEach(efforts, id: \.self) { Text($0).tag(Optional($0)) }
        }
    }
}

/// Grillを始める前に、AIと追加の依頼を尋ねる。
struct GrillSheet: View {
    let model: AppModel
    let item: TaskItem
    @State private var prompt = ""
    @State private var options = AgentOptions()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("「\(item.title)」をGrillする").font(.headline)
            TextField("Prompt(任意)。特に詰めたいことや、前提を書く", text: $prompt, axis: .vertical).lineLimit(4...10)
            AgentPickers(options: $options)
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Grill") {
                    model.chat.startGrill(item.id, agent: options.agent, model: options.model, effort: options.effort, request: prompt)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
        .onAppear { options.agent = model.agent }
    }
}
