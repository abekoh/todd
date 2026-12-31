import AppKit
import SwiftUI
import ToddCore

struct ChatView: View {
    let model: AppModel
    private var chat: ChatController { model.chat }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(chat.tabs) { TabButton(model: model, tab: $0) }
                    }
                    .frame(maxHeight: .infinity)
                }
                .scrollIndicators(.never)
                if let label = chat.openLabel, let tab = chat.selectedTab, chat.agents[tab.id] != nil {
                    Button(label, systemImage: "arrow.up.forward.app") { chat.openOutside(tab.id) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help(label)
                }
                if chat.terminalPlugins.count > 1 { terminalMenu }
                Menu("チャットを追加", systemImage: "plus") {
                    ForEach(ChatAgent.allCases, id: \.self) { agent in
                        Button(agent == model.agent ? "\(agent.name)(既定)" : agent.name) { chat.open(agent: agent) }
                    }
                }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("AIを選んでチャットを追加")
                .disabled(chat.unavailable != nil)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(model.appearance.textStyle)
        .background(Color(nsColor: model.appearance.background))
        .terminalSwitchAlert(chat, inSettings: false)
    }

    private var terminalMenu: some View {
        Menu("端末のツール", systemImage: "terminal") {
            let current = chat.terminalPlugin
            ForEach(chat.terminalPlugins) { plugin in
                Toggle(plugin.name, isOn: Binding { plugin.id == current } set: { _ in
                    if plugin.id != current { chat.requestSwitch(to: plugin, model.snapshot?.configuration.plugins[plugin.id]) }
                })
            }
        }
        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("AIの端末を動かすツール")
    }

    @ViewBuilder private var content: some View {
        if let reason = chat.unavailable {
            ContentUnavailableView {
                Label("チャットを使えません", systemImage: "bubble.left.and.exclamationmark.bubble.right")
            } description: {
                Text(reason)
            } actions: {
                Button("もう一度試す") { Task { await chat.connect() } }
            }
        } else if let tab = chat.selectedTab {
            if let reason = chat.stopped[tab.id] {
                StoppedView(model: model, tab: tab, reason: reason)
            } else if let terminal = chat.terminal(tab.id) {
                TerminalContainer(terminal: terminal, appearance: model.appearance).padding(.leading, 8).padding(.top, 4)
            } else {
                ProgressView(tab.kind == .work ? "作業場を準備しています" : "AIを起動しています").controlSize(.small)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

extension View {
    /// AIの端末のツールを切り替える前の確認。操作したウィンドウに出す。
    func terminalSwitchAlert(_ chat: ChatController, inSettings: Bool) -> some View {
        alert(
            "\(chat.switchRequest?.plugin.name ?? "")に切り替えますか?",
            isPresented: Binding { chat.switchRequest?.isFromSettings == inSettings } set: { if !$0 { chat.switchRequest = nil } },
            presenting: chat.switchRequest
        ) { request in
            Button("切り替える", role: request.running == [] ? nil : .destructive) { chat.confirmSwitch(request) }
            Button("キャンセル", role: .cancel) {}
        } message: { request in
            let effect = switch request.running {
            case nil: "いまのツールに問い合わせられないため、動いているAIが残る可能性があります。"
            case []?: "動いているAIはありません。"
            case let names?: "次のAIを止めます。会話は、切り替えたあとで再開できます。\n\(names.joined(separator: "\n"))"
            }
            let settings = request.plugin.describe(request.configuration)
            Text("AIの起動コマンドと環境変数を、このツールに渡します。\n\(effect)\(settings.isEmpty ? "" : "\n\n設定:\n\(settings)")")
        }
    }
}

private struct TabButton: View {
    let model: AppModel
    let tab: ChatTab
    @State private var isConfirming = false

    var body: some View {
        let isSelected = model.chat.selection == tab.id
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(needsAttention ? AnyShapeStyle(Color(nsColor: model.appearance.attention)) : AnyShapeStyle(.secondary))
            Text(title).lineLimit(1).frame(maxWidth: 180)
            if tab.kind != .resident {
                Button("閉じる", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly).buttonStyle(.borderless).imageScale(.small).help("タブを閉じる")
            }
        }
        .fixedSize()
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        .onTapGesture { model.chat.select(tab.id) }
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .help(help)
        .contextMenu {
            Button("新しい会話") { model.chat.reset(tab.id, agent: model.agentForNewConversation(in: tab)) }
            if let label = model.chat.openLabel, model.chat.agents[tab.id] != nil {
                Button(label) { model.chat.openOutside(tab.id) }
            }
            if tab.kind != .resident { Button("閉じる", action: close) }
        }
        .alert("作業中のAIを止めて閉じますか?", isPresented: $isConfirming) {
            Button("止めて閉じる", role: .destructive) { model.chat.close(tab.id) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("作業場のファイルは残ります。会話は再開できません。")
        }
    }

    /// 進んでいる作業だけは、誤って止めないように確かめる。
    private func close() {
        if tab.kind == .work, model.chat.agents[tab.id]?.state == .working { isConfirming = true } else { model.chat.close(tab.id) }
    }

    private var isWaiting: Bool { model.chat.isBlocked(tab) || model.chat.isWaitingToStart(tab) }
    private var needsAttention: Bool { isWaiting || tab.hasFailed }

    private var symbol: String {
        if isWaiting { return "hand.raised.fill" }
        if tab.hasFailed { return "exclamationmark.triangle.fill" }
        return switch tab.kind {
        case .resident, .manual: "bubble.left"
        case .draft: "pencil.line"
        case .grill: tab.isLocating ? "magnifyingglass" : "questionmark.bubble"
        case .work: "hammer"
        }
    }

    private var title: String {
        let task = tab.task.flatMap { model.snapshot?[$0]?.title }
        return switch tab.kind {
        case .resident, .manual: tab.agent.name
        case .draft: "作成: \(task ?? "")"
        case .grill: "\(tab.isLocating ? "場所を特定" : "Grill"): \(task ?? "")"
        case .work: "作業: \(task ?? "")\(tab.repository.map { " (\(TaskWorkspace.label(of: $0)))" } ?? "")"
        }
    }

    private var help: String {
        if model.chat.isBlocked(tab) { return "許可か回答を待っています" }
        if model.chat.isWaitingToStart(tab) { return "起動時の確認を待っている可能性があります" }
        return tab.hasFailed ? "作成に失敗しました" : title
    }
}

private struct StoppedView: View {
    let model: AppModel
    let tab: ChatTab
    let reason: String

    var body: some View {
        ContentUnavailableView {
            Label(reason, systemImage: "stop.circle")
        } actions: {
            HStack {
                if tab.kind == .draft, let task = tab.task {
                    Button("作成をやり直す") { model.retryDraft(task) }
                }
                if tab.kind == .work, let item = tab.task.flatMap({ model.snapshot?[$0] }), model.chat.workspaces[item.id]?.contains(where: { $0.repository == tab.repository }) != true {
                    Button("場所を選ぶ") { model.requestStart(item, only: .some(tab.repository)) }
                }
                if tab.hasConversation {
                    Button("会話を再開") { model.chat.resume(tab.id) }
                }
                if tab.kind != .draft {
                    Button("新しい会話") { model.chat.reset(tab.id, agent: model.agentForNewConversation(in: tab)) }
                }
            }
        }
    }
}

/// タブを切り替えても端末を作り直さないように、いまの端末を差し込むだけの枠。
private struct TerminalContainer: NSViewRepresentable {
    let terminal: ChatTerminal
    let appearance: AppearanceConfiguration

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        let view = terminal.view
        view.appearanceConfiguration = appearance
        guard view.superview !== container else { return }
        for old in container.subviews { old.removeFromSuperview() }
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        container.window?.makeFirstResponder(view)
    }
}
