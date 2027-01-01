import SwiftUI
import ToddCore

/// このMacへの登録の状態。設定画面とStartの画面で使う。
@MainActor
@Observable
final class IntegrationStatus {
    private(set) var states: [Integrations.Item: Integrations.State] = [:]
    private(set) var files: [Integrations.Item: String] = [:]
    private(set) var error: String?
    @ObservationIgnored private let model: AppModel

    init(_ model: AppModel) { self.model = model }

    func load() async {
        let integrations = model.integrations(in: await AgentEnvironment.shared.value)
        // Gitの設定を調べるために、外部のコマンドを待つ。
        (states, files) = await Task.detached {
            let items = Integrations.Item.allCases
            return (
                Dictionary(uniqueKeysWithValues: items.map { ($0, integrations.state(of: $0)) }),
                Dictionary(uniqueKeysWithValues: items.map { ($0, integrations.file(of: $0)) })
            )
        }.value
    }

    func change(_ item: Integrations.Item, isOn: Bool) async {
        let integrations = model.integrations(in: await AgentEnvironment.shared.value)
        do {
            try await Task.detached { try isOn ? integrations.register(item) : integrations.unregister(item) }.value
            error = nil
        } catch {
            self.error = (error as? ToddError)?.message ?? error.localizedDescription
        }
        await load()
    }
}

struct IntegrationSettings: View {
    let model: AppModel
    @State private var status: IntegrationStatus
    @State private var isDenied = false
    @Environment(\.controlActiveState) private var activeState

    init(model: AppModel) {
        self.model = model
        _status = State(initialValue: IntegrationStatus(model))
    }

    var body: some View {
        Form {
            Section {
                row(.command, "todd コマンド", "ターミナルとAIのhookから使います。")
            } header: {
                Text("コマンド")
            }
            Section {
                row(.claudeSkills, "Claude Code", "どのフォルダで開いたClaude Codeからも、TODDのスキルを使えるようにします。")
                row(.codexSkills, "Codex", "どのフォルダで開いたCodexからも、TODDのスキルを使えるようにします。")
            } header: {
                Text("AIのスキル")
            } footer: {
                Text("タスクの作成と更新、Grill、内容の作成、優先度の整理の4つを、まとめて登録します。スキルは todd コマンドを使うので、両方を登録してください。")
            }
            Section {
                row(.claude, "Claude Code", "作業場で動くAIの状態を受け取り、タスクの待ち状態に反映します。")
                row(.codex, "Codex", "登録したあとで、Codexの /hooks を開き、TODDのhookを信頼してください。信頼するまでは届きません。")
            } header: {
                Text("AIのhook")
            } footer: {
                Text("オーナーが自分で開いたAIも、作業場の中なら対象になります。ほかの場所では何も記録しません。hookは todd コマンドを使うので、両方を登録してください。")
            }
            Section {
                row(.ignore, Integrations.markerName, "作業場に置く目印を、どのリポジトリでもコミットの対象から外します。")
            } header: {
                Text("Git")
            }
            Section {
                row(.herdr, "TODDのmod", "スペースからタスクを開くマークと、成果物の確認と完了のカードを加えます。")
            } header: {
                Text("Herdr.app")
            } footer: {
                Text("いまのレイアウトを複製して切り替えるので、Herdr.appを開いてから登録してください。解除すると、もとのレイアウトに戻ります。modは todd コマンドを使うので、両方を登録してください。")
            }
            if let error = status.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
            }
            if isDenied {
                Section("通知") {
                    Label("TODDの通知が止められています。システム設定の「通知」で許可してください。", systemImage: "bell.slash")
                }
            }
        }
        .formStyle(.grouped)
        // ターミナルなどで変えて戻ってきたときにも、調べ直す。
        .task(id: activeState) {
            await status.load()
            isDenied = await model.notifications.isDenied()
        }
    }

    private func row(_ item: Integrations.Item, _ name: String, _ purpose: String) -> some View {
        let state = status.states[item]
        return LabeledContent {
            switch state {
            case nil: ProgressView().controlSize(.small)
            case .registered: Button("解除") { change(item, false) }
            case .missing: Button("登録") { change(item, true) }
            case .outdated:
                Button("解除") { change(item, false) }
                Button("登録し直す") { change(item, true) }
            case .blocked: EmptyView()
            }
        } label: {
            Text(name)
            Text(purpose)
            if let file = status.files[item] { Text(LocalPath.abbreviate(file)).textSelection(.enabled) }
            switch state {
            case .registered: Label("登録済み", systemImage: "checkmark.circle.fill")
            case .outdated(let reason), .blocked(let reason): Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .missing, nil: EmptyView()
            }
        }
    }

    private func change(_ item: Integrations.Item, _ isOn: Bool) { Task { await status.change(item, isOn: isOn) } }
}
