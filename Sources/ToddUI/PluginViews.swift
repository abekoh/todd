import SwiftUI
import ToddCore

/// ボタンを押した場所と、その内容
struct PluginActionRequest: Identifiable {
    let id = UUID()
    let plugin: Plugin
    let action: PluginManifest.Action
    let context: PluginContext
}

/// 入力を尋ねて、プラグインの操作を実行する。入力がなければ、確認だけにする。
struct PluginActionSheet: View {
    let model: AppModel
    let request: PluginActionRequest
    @State private var values: [String: String] = [:]
    @State private var choices: [String: [PluginChoice]] = [:]
    @State private var isLoading = false
    @State private var isRunning = false
    @State private var outcome: PluginOutcome?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    private var inputs: [PluginManifest.Setting] { request.action.inputs ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label { Text(request.action.label).font(.headline) } icon: { PluginIcon(plugin: request.plugin) }
            Text(request.plugin.name).font(.callout).foregroundStyle(.secondary)
            if let outcome {
                result(outcome)
            } else if isLoading {
                HStack { ProgressView().controlSize(.small); Text("選択肢を取得しています").foregroundStyle(.secondary) }
            } else if !inputs.isEmpty {
                Form { ForEach(inputs, id: \.key, content: field) }.formStyle(.columns)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                if isRunning { ProgressView().controlSize(.small) }
                Spacer()
                if outcome == nil {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(isRunning)
                    Button("Run", action: run).keyboardShortcut(.defaultAction).disabled(isRunning || isLoading || isIncomplete)
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled(isRunning)
        .task { await load() }
    }

    @ViewBuilder private func field(_ input: PluginManifest.Setting) -> some View {
        let text = Binding { values[input.key] ?? input.defaultText ?? "" } set: { values[input.key] = $0 }
        switch input.type {
        case .boolean:
            Toggle(input.label, isOn: Binding { text.wrappedValue == "true" } set: { text.wrappedValue = String($0) })
        case .choice:
            let options = input.dynamic == true ? choices[input.key] ?? [] : (input.choices ?? []).map { PluginChoice(value: $0, label: $0) }
            Picker(title(input), selection: text) {
                Text("指定しない").tag("")
                ForEach(options) { Text($0.label).tag($0.value) }
            }
        case .string, .number:
            TextField(title(input), text: text)
        case .text:
            LabeledContent(title(input)) {
                TextEditor(text: text)
                    .font(.body).frame(height: 96)
                    .overlay { Rectangle().strokeBorder(.quaternary) }
                    .accessibilityLabel(input.label)
            }
        }
    }

    private func title(_ input: PluginManifest.Setting) -> String {
        input.required == true ? "\(input.label)(必須)" : input.label
    }

    /// 必須の入力が空のままか
    private var isIncomplete: Bool {
        inputs.contains { $0.required == true && (values[$0.key] ?? $0.defaultText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    @ViewBuilder private func result(_ outcome: PluginOutcome) -> some View {
        Text(outcome.message ?? "実行しました").fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        if let link = outcome.url, let url = URL(string: link) {
            Button(link) { model.openLink(url) }.buttonStyle(.link).lineLimit(1).truncationMode(.middle)
        }
    }

    private func load() async {
        guard request.action.hasDynamicInputs else { return }
        isLoading = true
        let request = request
        do {
            choices = try await model.plugins.run { try $0.choices(request.plugin, request.action, request.context) }
            // 選択肢にない既定の値は、指定しないものとする。
            for input in inputs where input.dynamic == true {
                if let value = input.defaultText, choices[input.key]?.contains(where: { $0.value == value }) != true { values[input.key] = "" }
            }
        } catch {
            failure = (error as? ToddError)?.message ?? error.localizedDescription
        }
        isLoading = false
    }

    private func run() {
        isRunning = true
        failure = nil
        var filled: [String: String] = [:]
        for input in inputs {
            let value = values[input.key] ?? input.defaultText ?? ""
            // 選んでいない項目と、空の数値は渡さない。
            if !value.isEmpty || input.type == .string || input.type == .text { filled[input.key] = value }
        }
        let request = request, inputs = filled
        Task {
            do {
                let result = try await model.plugins.run { try $0.run(request.plugin, request.action, request.context, inputs: inputs) }
                await model.refresh()
                outcome = result
                if let prompt = result.prompt, let task = request.context.task?.id {
                    model.chat.startPluginChat(task, plugin: request.plugin.id, request: prompt, agent: model.agent)
                    // 見せる結果がなければ、チャットがすぐ見えるように閉じる。
                    if result.message == nil, result.url == nil { dismiss() }
                }
                if let task = request.context.task?.id, request.plugin.manifest.view != nil { model.plugins.refreshView(request.plugin, task: task) }
            } catch {
                failure = (error as? ToddError)?.message ?? error.localizedDescription
            }
            isRunning = false
        }
    }
}

/// Noteの右上に出す、プラグインのボタン
struct PluginNoteMenu: View {
    let model: AppModel

    var body: some View {
        let isDaily = if case .daily = model.editor.document { true } else { false }
        let actions = isDaily ? model.plugins.actions(.daily) : model.plugins.actions(.note, task: model.selectedTask?.id)
        if !actions.isEmpty {
            Menu {
                ForEach(actions, id: \.action.id) { plugin, action in
                    Button { model.requestPlugin(plugin, action) } label: { PluginActionLabel(plugin: plugin, action: action) }
                }
            } label: {
                Label("プラグインの操作", systemImage: "puzzlepiece.extension").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("プラグインの操作")
        }
    }
}

/// タスクの詳細の、Logsの後ろに出す欄
struct PluginSection: View {
    let model: AppModel
    let view: PluginRecords.View

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array((view.display.rows ?? []).enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let label = row.label { Text(label).foregroundStyle(.secondary) }
                    if let link = row.url, let url = URL(string: link) {
                        Button(row.text) { model.openLink(url) }.buttonStyle(.link).help(link)
                    } else {
                        Text(row.text).textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                }
            }
            if let error = view.error {
                Label("取得できませんでした: \(error)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: model.appearance.attention)).textSelection(.enabled)
            }
        }
        .font(.system(size: TextPane.fieldSize))
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: model.appearance.field), in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
    }
}
