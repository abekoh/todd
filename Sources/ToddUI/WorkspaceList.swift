import SwiftUI
import ToddCore

/// 作業場ごとの、AIの状態と操作。端末は外のアプリで見るので、ここには出さない。
struct WorkspaceList: View {
    let model: AppModel
    let item: TaskItem
    /// 作業中だが止めてよいか、確認しているタブ
    @State private var halting: ChatTab?
    private var chat: ChatController { model.chat }

    var body: some View {
        let places = model.places(of: item)
        if !places.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(places, id: \.self) { place in
                    row(place, among: places.compactMap { $0 })
                    ForEach(chat.sessions(of: item.id, repository: place)) { session in sessionRow(session) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .controlSize(.small)
            .alert("作業中のAIを止めますか?", isPresented: Binding { halting != nil } set: { if !$0 { halting = nil } }, presenting: halting) { tab in
                Button("止める", role: .destructive) { chat.halt(tab.id) }
                Button("キャンセル", role: .cancel) {}
            } message: { _ in
                Text("作業場のファイルと会話は残ります。会話は、あとで再開できます。")
            }
        }
    }

    private func row(_ repository: String?, among all: [String]) -> some View {
        let tab = chat.workTab(of: item.id, repository: repository)
        let entry = item.workspaces[repository: repository]
        let state = state(tab), reason = tab.flatMap { chat.stopped[$0.id] }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                symbol(state)
                Text(repository.map { TaskWorkspace.label(of: $0, among: all) } ?? "タスク用のフォルダ").lineLimit(1).help(repository ?? entry?.folder ?? "")
                if let branch = entry?.branch { Text(branch).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                Text(state.label).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let tab { buttons(tab) } else if !item.isDone {
                    Button("Start", systemImage: "play") { model.requestStart(item, only: .some(repository)) }.disabled(chat.unavailable != nil)
                }
            }
            if let reason {
                Text(reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.leading, 24)
            }
        }
        .font(.callout)
    }

    @ViewBuilder private func buttons(_ tab: ChatTab) -> some View {
        if chat.agents[tab.id] != nil {
            if let label = chat.openLabel {
                Button(label, systemImage: "arrow.up.forward.app") { chat.openOutside(tab.id) }
            }
            Button("停止", systemImage: "stop") {
                if chat.agents[tab.id]?.state == .working { halting = tab } else { chat.halt(tab.id) }
            }
            .help("AIを止める。会話は、あとで再開できる")
        } else if chat.stopped[tab.id] != nil {
            if tab.hasConversation { Button("会話を再開", systemImage: "play") { chat.resume(tab.id) } }
            if !item.isDone {
                Button("新しく始める", systemImage: "arrow.counterclockwise") { model.requestStart(item, only: .some(tab.repository)) }
                    .help("場所とAIを選び、新しい会話で始める")
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func sessionRow(_ session: AgentSession) -> some View {
        HStack(spacing: 8) {
            let state = state(session.state)
            symbol(state)
            Text("自分で開いた\(session.agent.name)").lineLimit(1)
            Text(state.label).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if let label = chat.openLabel, session.terminal != nil {
                Button(label, systemImage: "arrow.up.forward.app") { chat.openOutside(session.id) }
            }
        }
        .font(.callout)
        .padding(.leading, 24)
    }

    private typealias Status = (symbol: String, label: String, needsOwner: Bool)

    private func symbol(_ state: Status) -> some View {
        Image(systemName: state.symbol)
            .foregroundStyle(state.needsOwner ? AnyShapeStyle(Color(nsColor: model.appearance.attention)) : AnyShapeStyle(.secondary))
            .frame(width: 16)
            .accessibilityHidden(true)
    }

    private func state(_ tab: ChatTab?) -> Status {
        guard let tab else { return ("circle", "始めていない", false) }
        if chat.isWaitingToStart(tab) { return state(.blocked) }
        if let agent = chat.agents[tab.id] { return state(agent.state) }
        return chat.stopped[tab.id] == nil ? ("circle.dotted", "準備しています", false) : ("stop.circle", "止まっています", false)
    }

    private func state(_ state: RunningAgent.State?) -> Status {
        switch state {
        case .working: ("hammer.fill", "作業中", false)
        case .blocked: ("hand.raised.fill", "許可か回答を待っています", true)
        case .done: ("checkmark.circle", "応答を終えました", true)
        case .idle, nil: ("circle.dotted", "起動しました", false)
        }
    }
}
