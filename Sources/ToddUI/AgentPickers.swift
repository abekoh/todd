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
                    Picker("effort", selection: $options.effort) {
                        Text("既定").tag(String?.none)
                        Divider()
                        ForEach(AgentCommand.efforts, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                }
            }
            .fixedSize()
            Text(options.agent == .claude ? standard : "モデルとeffortは、Codexの設定に従います。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
