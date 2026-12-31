import SwiftUI
import ToddCore

/// 作業場が複数あるタスクで、1つずつの状態と操作を並べる。
struct WorkspaceList: View {
    let model: AppModel
    let item: TaskItem
    private var chat: ChatController { model.chat }

    var body: some View {
        let places = model.places(of: item)
        if places.count > 1 {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(places, id: \.self) { place in row(place, among: places.compactMap { $0 }) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .controlSize(.small)
        }
    }

    private func row(_ repository: String?, among all: [String]) -> some View {
        let tab = chat.workTab(of: item.id, repository: repository)
        let entry = item.workspaces[repository: repository]
        return HStack(spacing: 8) {
            let state = state(tab)
            Image(systemName: state.symbol)
                .foregroundStyle(state.needsOwner ? AnyShapeStyle(Color(nsColor: model.appearance.attention)) : AnyShapeStyle(.secondary))
                .frame(width: 16).help(state.label)
            Text(repository.map { TaskWorkspace.label(of: $0, among: all) } ?? "タスク用のフォルダ").lineLimit(1).help(repository ?? entry?.folder ?? "")
            if let branch = entry?.branch { Text(branch).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            Spacer()
            if let tab {
                Button("Open", systemImage: "hammer") { chat.select(tab.id) }.help("作業のタブを開く")
                if let label = chat.openLabel, chat.agents[tab.id] != nil {
                    Button(label, systemImage: "arrow.up.forward.app") { chat.openOutside(tab.id) }
                }
            } else if !item.isDone {
                Button("Start", systemImage: "play") { model.requestStart(item, only: .some(repository)) }.disabled(chat.unavailable != nil)
            }
        }
        .font(.callout)
    }

    private func state(_ tab: ChatTab?) -> (symbol: String, label: String, needsOwner: Bool) {
        guard let tab else { return ("circle", "始めていない", false) }
        if chat.isBlocked(tab) || chat.isWaitingToStart(tab) { return ("hand.raised.fill", "許可か回答を待っています", true) }
        return switch chat.agents[tab.id]?.state {
        case .working: ("hammer.fill", "作業中", false)
        case .done: ("checkmark.circle", "応答を終えました", true)
        case .idle, .blocked, nil: chat.agents[tab.id] == nil ? ("stop.circle", "AIは止まっています", false) : ("circle.dotted", "起動しました", false)
        }
    }
}
