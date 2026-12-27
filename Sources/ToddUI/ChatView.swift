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
                Button("チャットを追加", systemImage: "plus") { chat.open(agent: model.agent) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("チャットを追加")
                    .disabled(chat.unavailable != nil)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder private var content: some View {
        if let reason = chat.unavailable {
            ContentUnavailableView(reason, systemImage: "bubble.left.and.exclamationmark.bubble.right")
        } else if let tab = chat.selectedTab {
            if let reason = chat.stopped[tab.id] {
                StoppedView(model: model, tab: tab, reason: reason)
            } else if let terminal = chat.terminal(tab.id) {
                TerminalContainer(terminal: terminal).padding(.leading, 8).padding(.top, 4)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

private struct TabButton: View {
    let model: AppModel
    let tab: ChatTab

    var body: some View {
        let isSelected = model.chat.selection == tab.id
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(needsAttention ? .orange : .secondary)
            Text(title).lineLimit(1).frame(maxWidth: 180)
            if tab.kind != .resident {
                Button("閉じる", systemImage: "xmark") { model.chat.close(tab.id) }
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
            Button("新しい会話") { model.chat.reset(tab.id, agent: model.agent) }
            if tab.kind != .resident { Button("閉じる") { model.chat.close(tab.id) } }
        }
    }

    private var isWaiting: Bool { tab.needsPermission || model.chat.isWaitingToStart(tab) }
    private var needsAttention: Bool { isWaiting || tab.hasFailed }

    private var symbol: String {
        if isWaiting { return "hand.raised.fill" }
        if tab.hasFailed { return "exclamationmark.triangle.fill" }
        return switch tab.kind {
        case .resident, .manual: "bubble.left"
        case .draft: "pencil.line"
        case .grill: "questionmark.bubble"
        }
    }

    private var title: String {
        let task = tab.task.flatMap { model.snapshot?[$0]?.title }
        return switch tab.kind {
        case .resident, .manual: tab.agent.name
        case .draft: "作成: \(task ?? "")"
        case .grill: "Grill: \(task ?? "")"
        }
    }

    private var help: String {
        if tab.needsPermission { return "許可か回答を待っています" }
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
                    Button("作成をやり直す") { model.chat.startDraft(task, agent: model.agent) }
                }
                if tab.hasConversation {
                    Button("会話を再開") { model.chat.resume(tab.id) }
                }
                if tab.kind != .draft {
                    Button("新しい会話") { model.chat.reset(tab.id, agent: model.agent) }
                }
            }
        }
    }
}

/// タブを切り替えても端末を作り直さないように、いまの端末を差し込むだけの枠。
private struct TerminalContainer: NSViewRepresentable {
    let terminal: ChatTerminal

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        let view = terminal.view
        guard view.superview !== container else { return }
        for old in container.subviews { old.removeFromSuperview() }
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        container.window?.makeFirstResponder(view)
    }
}
