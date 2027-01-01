import SwiftUI
import ToddCore

/// 完了の画面で確かめる内容と、その進み具合。
@MainActor
@Observable
final class CompletionReview: Identifiable {
    enum PullState: Equatable { case checking, known(PullRequest), failed(String) }

    let item: TaskItem
    let subtasks: [TaskItem]
    let pulls: [String]
    private(set) var pullStates: [String: PullState] = [:]
    /// まだ調べていなければ `nil`
    private(set) var cleanup: CleanupCheck?
    /// 作業場も片付けるか。初めは選んでおく。
    var isCleaning = true
    private(set) var isRunning = false
    /// 途中で失敗したときの、済んだことと理由
    private(set) var failed: CompletionResult?
    /// プラグインのチェックボックス
    let plugins: [(plugin: Plugin, completion: PluginManifest.Completion)]
    var selectedPlugins: Set<String>
    /// 完了にはできたが、失敗したプラグインの操作
    private(set) var warnings: [String] = []
    private let chat: ChatController

    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }

    init(_ item: TaskItem, subtasks: [TaskItem], chat: ChatController, plugins: [(plugin: Plugin, completion: PluginManifest.Completion)] = []) {
        (self.item, self.subtasks, self.chat, self.plugins) = (item, subtasks, chat, plugins)
        selectedPlugins = Set(plugins.filter { $0.completion.checked == true }.map(\.plugin.id))
        pulls = ([item] + subtasks).flatMap(PullRequests.urls).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    var canClean: Bool { if case .ready = cleanup { true } else { false } }
    /// 片付けられるかが分かるまで待つ。PRの状態は待たない。
    var canComplete: Bool { cleanup != nil && !isRunning }

    /// PRの状態と、片付けられるかを調べる。
    func load() async {
        for url in pulls { pullStates[url] = .checking }
        await withTaskGroup(of: Void.self) { group in
            for url in pulls { group.addTask { await self.check(url) } }
            group.addTask { await self.checkCleanup() }
        }
    }

    private func checkCleanup() async { cleanup = await chat.checkCleanup(item.id) }

    private func check(_ url: String) async {
        do {
            pullStates[url] = .known(try await chat.checkPullRequest(url))
        } catch {
            pullStates[url] = .failed((error as? ToddError)?.message ?? error.localizedDescription)
        }
    }

    /// 完了にできたら `true` を返す。失敗したら、済んだことと理由を画面に残す。
    func complete() async -> Bool {
        guard canComplete else { return false }
        isRunning = true
        failed = nil
        let result = await chat.complete(item.id, includingSubtasks: !subtasks.isEmpty, cleaning: canClean && isCleaning, plugins: plugins.map(\.plugin.id).filter(selectedPlugins.contains))
        if !result.isDone {
            failed = result
            await checkCleanup()
        }
        isRunning = false
        warnings = result.warnings
        return result.isDone
    }
}

/// タスクを完了にする前に、残りがないかを確かめる。確かめる項目は `CompletionSection` を並べて増やす。
struct CompletionSheet: View {
    let model: AppModel
    @Bindable var review: CompletionReview
    @Environment(\.dismiss) private var dismiss
    private var item: TaskItem { model.snapshot?[review.item.id] ?? review.item }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("「\(item.title)」を完了にする").font(.headline).fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .vertical) {
                sections
                ScrollView { sections }
            }
            .frame(maxHeight: 420)
            if let failed = review.failed { failure(failed) }
            HStack {
                if review.isRunning { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(review.isRunning)
                Button("Complete") {
                    Task {
                        let isDone = await review.complete()
                        await model.refresh()
                        guard isDone else { return }
                        dismiss()
                        if !review.warnings.isEmpty { model.errorMessage = review.warnings.joined(separator: "\n") }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!review.canComplete)
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(review.isRunning)
        .task { await review.load() }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !review.subtasks.isEmpty {
                CompletionSection("未完了のサブタスク（まとめて完了にします）") {
                    ForEach(review.subtasks) { Label($0.title, systemImage: "circle").lineLimit(1) }
                }
            }
            if !review.pulls.isEmpty {
                CompletionSection("PR") { ForEach(review.pulls, id: \.self, content: pull) }
            }
            if !item.outputs.isEmpty {
                CompletionSection("成果物") { ForEach(item.outputs, id: \.url) { OutputRow(model: model, task: item.id, output: $0) } }
            }
            let agents = ([review.item] + review.subtasks).flatMap(model.workAgents)
            if !agents.isEmpty {
                CompletionSection("作業のAI（TODDが始めたAIは終了します）") {
                    ForEach(agents) { Label("\($0.name): \($0.status)", systemImage: "terminal").lineLimit(1) }
                }
            }
            ForEach(review.plugins, id: \.plugin.id) { plugin, completion in
                CompletionSection(plugin.name) {
                    Toggle(completion.label, isOn: Binding { review.selectedPlugins.contains(plugin.id) } set: {
                        if $0 { review.selectedPlugins.insert(plugin.id) } else { review.selectedPlugins.remove(plugin.id) }
                    })
                    .disabled(review.isRunning)
                }
            }
            cleanup
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var cleanup: some View {
        switch review.cleanup {
        case nil:
            HStack { ProgressView().controlSize(.small); Text("作業場を調べています").foregroundStyle(.secondary) }.font(.callout)
        case .nothing: EmptyView()
        case .ready(let hasWorktree):
            CompletionSection("作業場") {
                Toggle("Clean Up", isOn: $review.isCleaning)
                note(hasWorktree ? "worktreeを消します。ブランチと、タスク用のフォルダは残します。" : "AIのタブを閉じます。タスク用のフォルダは残します。")
            }
        case .refused(let reason):
            CompletionSection("作業場") {
                Toggle("Clean Up", isOn: .constant(false)).disabled(true)
                note(reason)
            }
        }
    }

    private func pull(_ url: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button { if let url = URL(string: url) { model.openLink(url) } } label: {
                Text(GitHubLink.label(url) ?? url).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain).pointerStyle(.link).help(url)
            Spacer(minLength: 0)
            switch review.pullStates[url] {
            case nil, .checking: ProgressView().controlSize(.small).accessibilityLabel("調べています")
            case .known(let pull): Label(pull.label, systemImage: pull.symbol).foregroundStyle(pull.state == .merged ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            case .failed(let reason):
                Label("調べられません", systemImage: "questionmark.circle").foregroundStyle(.secondary).help(reason)
            }
        }
    }

    private func failure(_ result: CompletionResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("完了にできませんでした: \(result.failure ?? "")", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Text(result.summary).foregroundStyle(.secondary)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// 完了の画面の1項目
private struct CompletionSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) { (self.title, self.content) = (title, content()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.bold()).foregroundStyle(.secondary)
            content
        }
    }
}

/// 成果物と、確認の操作。タスクの詳細と完了の画面に出す。
struct OutputRow: View {
    let model: AppModel
    let task: String
    let output: WorkOutput

    var body: some View {
        HStack(spacing: 8) {
            Button { if let url = URL(string: output.url) { model.openLink(url) } } label: {
                Label(output.title, systemImage: "doc.richtext").lineLimit(1).contentShape(.rect)
            }
            .buttonStyle(.plain).pointerStyle(.link).help(output.url)
            Spacer(minLength: 0)
            if output.isConfirmed {
                Label("確認済み", systemImage: "checkmark").foregroundStyle(.secondary)
            } else {
                Button("Confirm") { model.confirmOutput(output, in: task) }.controlSize(.small).help("確認済みにし、作業のAIに伝える")
            }
        }
    }
}

extension CompletionResult {
    /// 失敗するまでに済んだこと
    var summary: String {
        let done = [stopped > 0 ? "作業のAIを\(stopped)つ終了した" : nil, isCleaned ? "作業場を片付けた" : nil].compactMap(\.self)
        return done.isEmpty ? "何も変えていません。" : "ここまでに済んだこと: \(done.joined(separator: "、"))"
    }
}

private extension PullRequest {
    var label: String {
        switch state {
        case .open: isDraft ? "下書き" : "未マージ"
        case .merged: "マージ済み"
        case .closed: "マージせずに閉じた"
        }
    }
    var symbol: String {
        switch state {
        case .open: "circle.dotted"
        case .merged: "checkmark.circle"
        case .closed: "xmark.circle"
        }
    }
}
