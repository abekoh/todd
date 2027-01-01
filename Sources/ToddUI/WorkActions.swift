import SwiftUI
import ToddCore

/// 作業場で動くか、止まっているAI。端末は外のアプリで見るので、状態と操作だけを出す。
struct WorkAgent: Identifiable, Equatable {
    enum Phase: Equatable {
        case preparing, running(RunningAgent.State?)
        /// 起動時の確認を待っていそうか
        case stuck
        case stopped(reason: String, canResume: Bool)
    }

    /// タブか、オーナーが開いたAIの会話のID
    let id: String
    let name: String
    var branch: String?
    /// 受け持つリポジトリ。使わないフォルダなら `nil`。
    let repository: String?
    let phase: Phase
    /// 外のアプリで開ける端末があるか
    let hasTerminal: Bool
    /// 完了を宣言したか
    var hasDeclared = false

    var status: String {
        if hasDeclared { return "完了を宣言しました" }
        return switch phase {
        case .preparing: "準備しています"
        case .stuck, .running(.blocked): "許可か回答を待っています"
        case .running(.working): "作業中"
        case .running(.done): "応答を終えました"
        case .running(.idle), .running(nil): "起動しました"
        case .stopped(let reason, _): reason
        }
    }
    var isStopped: Bool { if case .stopped = phase { true } else { false } }
    var canResume: Bool { if case .stopped(_, true) = phase { true } else { false } }
}

extension AppModel {
    /// タスクの作業場のAI。まだ始めていない作業場は含めない。
    func workAgents(of item: TaskItem) -> [WorkAgent] {
        let places = places(of: item), names = places.compactMap { $0 }
        return places.flatMap { repository -> [WorkAgent] in
            let name = repository.map { TaskWorkspace.label(of: $0, among: names) } ?? "タスク用のフォルダ"
            let own = chat.workTab(of: item.id, repository: repository).map { tab in
                let agent = chat.agents[tab.id]
                let phase: WorkAgent.Phase = if chat.isWaitingToStart(tab) {
                    .stuck
                } else if let agent {
                    .running(agent.state)
                } else {
                    chat.stopped[tab.id].map { .stopped(reason: $0, canResume: tab.hasConversation) } ?? .preparing
                }
                return WorkAgent(
                    id: tab.id, name: name, branch: item.workspaces[repository: repository]?.branch, repository: repository,
                    phase: phase, hasTerminal: agent != nil, hasDeclared: tab.hasDeclaredCompletion
                )
            }
            return [own].compactMap { $0 } + chat.sessions(of: item.id, repository: repository).map { session in
                WorkAgent(
                    id: session.id, name: "\(name)で自分で開いた\(session.agent.name)", repository: repository,
                    phase: .running(session.state), hasTerminal: session.terminal != nil
                )
            }
        }
    }

    /// 作業を始めるボタンの名前。端末を外のアプリで開くなら、その名前も入れる。
    var startLabel: String { chat.openLabel == nil ? "Start" : "Start with \(chat.terminalTool?.name ?? "")" }
}

/// タスク名の下に、待ち状態と、AIの状態や止まった理由を1行で示す。待ち状態は×で「なし」に変えられる。
struct WorkSummary: View {
    let model: AppModel
    let item: TaskItem
    private var isWorking: Bool { model.chat.workingTasks.contains(item.id) }

    var body: some View {
        let agents = model.workAgents(of: item)
        let states = [model.isCandidate(item) ? "完了の候補" : nil, item.waiting?.label].compactMap { $0 }
        if item.waiting != nil || !agents.isEmpty {
            HStack(spacing: 6) {
                symbol.frame(width: 16)
                // 幅が足りないときは、×が隠れないように、AIの状態の側を省略する。
                if !states.isEmpty {
                    Text(states.joined(separator: " ・ ")).lineLimit(1).fixedSize().textSelection(.enabled)
                }
                if item.waiting.canClear(isWorking: isWorking) {
                    Button("待ち状態を解除", systemImage: "xmark") { model.setWaiting(item.id, nil) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .imageScale(.small)
                        .help("待ち状態を解除")
                }
                if !agents.isEmpty {
                    Text((states.isEmpty ? "" : "・ ") + agents.map { describe($0, isOnly: agents.count == 1) }.joined(separator: " ・ "))
                        .lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                        .help(agents.map { describe($0, isOnly: true) }.joined(separator: "\n"))
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var symbol: some View {
        if item.waiting.showsProgress(isWorking: isWorking) {
            ProgressView().controlSize(.small).accessibilityLabel("作業中")
        } else if let waiting = item.waiting {
            Image(systemName: waiting.symbol)
                .foregroundStyle(waiting == .owner ? AnyShapeStyle(Color(nsColor: model.appearance.attention)) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "terminal").accessibilityHidden(true)
        }
    }

    /// 作業場が複数あるときは、1行に収まるように、ブランチを省く。
    private func describe(_ agent: WorkAgent, isOnly: Bool) -> String {
        "\(agent.name)\(isOnly ? agent.branch.map { " (\($0))" } ?? "" : ""): \(agent.status)"
    }
}

/// タイトルと状態の下に並べる、作業のAIの操作
struct WorkActions: View {
    let model: AppModel
    let item: TaskItem
    private var chat: ChatController { model.chat }

    var body: some View {
        if chat.cleaning.contains(item.id) {
            ProgressView().controlSize(.small)
            Text("片付け中").font(.callout).foregroundStyle(.secondary)
        } else {
            let agents = model.workAgents(of: item), hasTab = chat.workTab(of: item.id) != nil
            if !hasTab, !item.isDone {
                Button { model.requestStart(item) } label: { toolLabel(model.startLabel, symbol: "play") }
                    .help("専用の作業場を作り、AIに作業を依頼する")
                    .disabled(chat.unavailable != nil)
            }
            if let label = chat.openLabel {
                choice(agents.filter(\.hasTerminal)) { chat.openOutside($0.id) } label: { toolLabel(label, symbol: "arrow.up.forward.app") }
                    .help("AIの端末を外のアプリで開く")
            }
            choice(agents.filter(\.canResume)) { chat.resume($0.id) } label: { Label("Resume", systemImage: "play") }
                .help("止まったAIを、前の会話の続きから動かす")
            if !item.isDone {
                choice(agents.filter(\.isStopped)) { model.requestStart(item, only: .some($0.repository)) } label: {
                    Label("Start New", systemImage: "arrow.counterclockwise")
                }
                .help("場所とAIを選び、新しい会話で始める")
                if hasTab {
                    Button("Add Workspace", systemImage: "plus") { model.requestStart(item) }
                        .help("別のリポジトリでも、AIに作業を依頼する")
                        .disabled(chat.unavailable != nil)
                }
            } else if hasTab || chat.workspaces[item.id]?.contains(where: { $0.repository != nil }) == true {
                Button("Clean Up", systemImage: "trash") { chat.clean(item.id) }
                    .help("AIを止めてworktreeを消す。未コミットの変更があれば中止し、ブランチとフォルダは残す")
            }
        }
    }

    /// 対象が1つならボタンに、複数なら対象を選ぶメニューにする。
    @ViewBuilder private func choice(
        _ agents: [WorkAgent], action: @escaping (WorkAgent) -> Void, @ViewBuilder label: () -> some View
    ) -> some View {
        if agents.count == 1 {
            Button { action(agents[0]) } label: { label() }
        } else if !agents.isEmpty {
            Menu {
                ForEach(agents) { agent in Button("\(agent.name): \(agent.status)") { action(agent) } }
            } label: {
                label()
            }
            .fixedSize()
        }
    }

    /// 端末のプラグインの画像を添える。画像がなければ記号を使う。
    private func toolLabel(_ title: String, symbol: String) -> some View {
        Label {
            Text(title)
        } icon: {
            if chat.openLabel != nil, let logo = chat.terminalTool.flatMap(PluginIcon.logo) { Image(nsImage: logo) } else { Image(systemName: symbol) }
        }
    }
}
