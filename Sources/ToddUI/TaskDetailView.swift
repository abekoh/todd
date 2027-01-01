import AppKit
import SwiftUI
import ToddCore

/// タスクの詳細。左に固定項目、右にNoteを並べる。
struct TaskDetailView: View {
    let model: AppModel
    let item: TaskItem

    var body: some View {
        DetailSplitLayout {
            FixedSections(model: model, item: item)
                .overlay { TimelineDropArea { model.addLink(entry: $0) } }
        } right: {
            NoteTabs(model: model)
        }
        // 本文のリンクと同じく、安全な種類だけを開く。
        .environment(\.openURL, OpenURLAction { model.openLink($0); return .handled })
    }
}

/// 左右に分けるときの幅の計算
enum DetailSplit {
    static let minimum = 200.0

    /// 左の幅。両方に最小の幅を確保できなければ、半々にする。
    static func leftWidth(total: Double, ratio: Double) -> Double {
        guard canResize(total: total) else { return max(0, total / 2) }
        return min(max(total * ratio, minimum), total - minimum)
    }

    static func canResize(total: Double) -> Bool { total > minimum * 2 }
}

/// 左右に分け、左の比率を覚えておく。ウィンドウの大きさを変えたときは、比率を保って両方が伸び縮みする。
private struct DetailSplitLayout<Left: View, Right: View>: View {
    @ViewBuilder let left: Left
    @ViewBuilder let right: Right
    @AppStorage("taskDetailRatio") private var ratio = 0.5
    @State private var widthAtStart: Double?

    var body: some View {
        GeometryReader { geometry in
            let total = max(0, geometry.size.width - 1)
            let current = DetailSplit.leftWidth(total: total, ratio: ratio)
            HStack(spacing: 0) {
                left.frame(width: current).frame(maxHeight: .infinity).clipped()
                Divider().frame(width: 1)
                    .overlay {
                        if DetailSplit.canResize(total: total) {
                            Color.clear.frame(width: 9).contentShape(.rect)
                                .pointerStyle(.columnResize)
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                                    let start = widthAtStart ?? current
                                    widthAtStart = start
                                    ratio = DetailSplit.leftWidth(total: total, ratio: (start + drag.translation.width) / total) / total
                                }.onEnded { _ in widthAtStart = nil })
                        }
                    }
                    // つかめる範囲は線より広いので、左右の欄に隠れないように前に出す。
                    .zIndex(1)
                right.frame(width: total - current).frame(maxHeight: .infinity).clipped()
            }
        }
    }
}

/// 見出しの開閉。どのタスクでも同じ状態にし、Mac間で共有する。
enum SectionFolding {
    static let frontmatter = "Frontmatter"
    static let outputs = "Outputs"
    static let standard: Set<String> = [frontmatter]
}

private struct FixedSections: View {
    let model: AppModel
    let item: TaskItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                FoldingSection(model: model, name: SectionFolding.frontmatter) { FrontmatterField(editor: model.editor, appearance: model.appearance) }
                ForEach(FixedSection.allCases, id: \.self) { section in
                    FoldingSection(model: model, name: section.rawValue) { content(section) }
                    if section == .nextAction, !item.outputs.isEmpty {
                        FoldingSection(model: model, name: SectionFolding.outputs) { OutputList(model: model, item: item) }
                    }
                }
                ForEach(model.plugins.views(of: item.id), id: \.plugin.id) { plugin, view in
                    FoldingSection(model: model, name: plugin.manifest.view?.title ?? plugin.name) { PluginSection(model: model, view: view) }
                }
            }
            // 上のボタンと同じ幅にそろえる。
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 10)
        }
    }

    @ViewBuilder private func content(_ section: FixedSection) -> some View {
        switch section {
        case .links: LinkList(model: model, task: item.id).id(item.id)
        case .logs: LogTable(entries: model.editor.logs, appearance: model.appearance)
        case .context, .goal, .status, .nextAction:
            if let pane = model.editor.sections[section] { PaneField(pane: pane, prompt: section.prompt, appearance: model.appearance) }
        }
    }
}

private extension FixedSection {
    var prompt: String {
        switch self {
        case .context: "背景や前提"
        case .goal: "何ができたら完了か"
        case .status: "終わったこと、残っていること、詰まっていること"
        case .nextAction: "次にすること"
        case .links, .logs: ""
        }
    }
}

private struct FoldingSection<Content: View>: View {
    let model: AppModel
    let name: String
    @ViewBuilder let content: Content

    var body: some View {
        let isOpen = !model.collapsedSections.contains(name)
        VStack(alignment: .leading, spacing: 4) {
            Button { model.collapseSections([name], isOpen) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 12)
                    Text(name).font(.headline)
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(isOpen ? "開いています" : "閉じています")
            if isOpen { content }
        }
    }
}

// MARK: 編集欄

/// 内容に合わせて高さが変わる編集欄
private struct PaneField: View {
    let pane: TextPane
    var prompt = ""
    let appearance: AppearanceConfiguration

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GrowingPane(pane: pane, revision: pane.revision)
                .background(alignment: .topLeading) {
                    if pane.isEmpty { Text(prompt).font(.system(size: TextPane.fieldSize)).foregroundStyle(.tertiary).padding(.horizontal, 9).padding(.vertical, 5).accessibilityHidden(true) }
                }
                .background(Color(nsColor: appearance.field), in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(pane.error == nil ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color(nsColor: appearance.attention))) }
            PaneError(pane: pane, appearance: appearance)
        }
    }
}

private struct PaneError: View {
    let pane: TextPane
    let appearance: AppearanceConfiguration

    var body: some View {
        if let error = pane.error {
            Label("保存していません。\(error)", systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(Color(nsColor: appearance.attention)).textSelection(.enabled)
        }
    }
}

private struct FrontmatterField: View {
    let editor: EditorController
    let appearance: AppearanceConfiguration

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            PaneField(pane: editor.frontmatter, appearance: appearance)
            HStack {
                Text("欄を離れるか、⌘Sを押すと保存します。\(TaskFile.managedKeys.filter { $0 != "deletedAt" }.joined(separator: "、"))は変えられません。")
                    .font(.caption).foregroundStyle(.secondary)
                if editor.frontmatter.error != nil {
                    Spacer()
                    Button("元に戻す") { editor.revertFrontmatter() }.controlSize(.small)
                }
            }
        }
    }
}

private struct GrowingPane: NSViewRepresentable {
    let pane: TextPane
    /// 内容が変わったときに、高さを測り直させる。
    let revision: Int

    func makeNSView(context: Context) -> NSTextView { pane.textView }
    func updateNSView(_ view: NSTextView, context: Context) { view.invalidateIntrinsicContentSize() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: pane.height(width: width))
    }
}

/// NoteかDaily Noteの欄。右上のボタンで、表示と編集を切り替える。
struct NotePane: View {
    let model: AppModel
    let pane: TextPane

    var body: some View {
        let isReading = model.editor.isReading
        Group {
            if isReading {
                // 編集欄の文字は、保存していない内容も含み、変わるたびに番号が増える。
                let _ = pane.revision
                NoteReader(view: model.noteDisplay, id: "\(pane.kind)-\(pane.loads)", text: pane.text, appearance: model.appearance)
            } else {
                ScrollingPane(pane: pane)
            }
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 2) {
                button(isReading ? "編集に切り替える" : "表示に切り替える", isReading ? "pencil" : "eye", hint: " (⇧⌘E)") { model.editor.toggleReading() }
                button("別のウィンドウで開く", "macwindow.on.rectangle") { model.openNoteWindow() }
                PluginNoteMenu(model: model)
            }
            .padding(3)
            .background(.regularMaterial, in: .capsule)
            .overlay { Capsule().strokeBorder(.quaternary) }
            .padding(.top, 8)
            // スクロールバーと重ならないようにする。
            .padding(.trailing, 18)
        }
    }

    private func button(_ title: String, _ symbol: String, hint: String = "", action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol).frame(width: 24, height: 20).contentShape(.rect) }
            .labelStyle(.iconOnly).buttonStyle(.borderless).help(title + hint)
    }
}

struct ScrollingPane: NSViewRepresentable {
    let pane: TextPane

    func makeNSView(context: Context) -> NSScrollView { pane.scrollView! }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}

/// 左側のどこに落としても、タイムライン項目をLinksに加える。マウスの操作は下の欄に通す。
struct TimelineDropArea: NSViewRepresentable {
    let drop: (String) -> Void

    final class Area: NSView {
        var drop: (String) -> Void = { _ in }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }
        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let id = sender.draggingPasteboard.string(forType: .toddTimeline) else { return false }
            drop(id)
            return true
        }
    }

    func makeNSView(context: Context) -> Area {
        let view = Area()
        view.registerForDraggedTypes([.toddTimeline])
        return view
    }

    func updateNSView(_ view: Area, context: Context) { view.drop = drop }
}

// MARK: Links

private struct LinkList: View {
    let model: AppModel
    let task: String
    @State private var editing: String?
    @State private var isAdding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.editor.links.enumerated()), id: \.offset) { _, link in
                if editing == link.line, let url = link.url {
                    LinkForm(url: url.absoluteString, title: link.title == url.absoluteString ? "" : link.title, action: "変更") { url, title in
                        model.updateLink(link, url, title: title, in: task)
                    } close: { editing = nil }
                } else {
                    LinkRow(model: model, link: link) { editing = link.line } delete: { model.deleteLink(link, in: task) }
                }
                Divider()
            }
            if isAdding {
                LinkForm(action: "追加") { model.addLink($0, title: $1, to: task) } close: { isAdding = false }
            } else {
                Button("リンクを追加", systemImage: "plus") { isAdding = true }
                    .buttonStyle(.borderless).padding(.horizontal, 8).padding(.vertical, 6)
            }
        }
        .font(.system(size: TextPane.fieldSize))
        .background(Color(nsColor: model.appearance.field), in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
    }
}

/// オーナーが確認する成果物。登録はAIとCLIが行う。
private struct OutputList: View {
    let model: AppModel
    let item: TaskItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(item.outputs, id: \.url) { output in
                OutputRow(model: model, task: item.id, output: output).padding(.horizontal, 8).padding(.vertical, 6)
                if output != item.outputs.last { Divider() }
            }
        }
        .font(.system(size: TextPane.fieldSize))
        .background(Color(nsColor: model.appearance.field), in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
    }
}

private struct LinkRow: View {
    let model: AppModel
    let link: TaskBody.ReferenceLink
    let edit: () -> Void
    let delete: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            switch link.destination {
            case .task(let id):
                if let task = model.snapshot?[id] {
                    Button { model.select(.task(id)) } label: {
                        Label(task.title, systemImage: TimelineEntry.taskSymbol).lineLimit(1)
                    }
                    .buttonStyle(.plain).pointerStyle(.link)
                } else {
                    Label("リンク先がありません（\(link.title)）", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            case .url(let url):
                Button { model.openLink(url) } label: {
                    HStack(spacing: 8) {
                        icon(url).frame(width: 16, height: 16)
                        Text(link.title).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .help(url.absoluteString)
            }
            // 題名を広く見せるため、操作はマウスを載せたときだけ場所を取る。ふだんは右クリックのメニューからも使える。
            if isHovered {
                Group {
                    if link.url != nil { Button("編集", systemImage: "pencil", action: edit) }
                    Button("削除", systemImage: "trash", action: delete)
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .onHover { isHovered = $0 }
        .contextMenu {
            if let url = link.url {
                Button("ブラウザーで開く") { model.openLink(url) }
                Button("リンクをコピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
                Divider()
                Button("編集", action: edit)
            }
            Button("削除", action: delete)
        }
    }

    @ViewBuilder private func icon(_ url: URL) -> some View {
        if let plugin = model.timeline.catalog.plugin(for: url) {
            PluginIcon(plugin: plugin).foregroundStyle(.secondary).help(plugin.name)
        } else if let image = model.sites.icon(for: url) {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                // faviconには、明るい背景を前提にした黒いものが多い。
                .padding(1).background(colorScheme == .dark ? .white.opacity(0.85) : .clear, in: .rect(cornerRadius: 3))
        } else {
            Image(systemName: url.scheme == "mailto" ? "envelope" : "globe").foregroundStyle(.secondary)
        }
    }
}

private struct LinkForm: View {
    @State var url = ""
    @State var title = ""
    let action: String
    let submit: (String, String) -> Void
    let close: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("URL", text: $url).focused($isFocused).onSubmit(perform)
            TextField("題名(省くと自動で付きます)", text: $title).onSubmit(perform)
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Button(action, action: perform).disabled(isEmpty)
            }
            .controlSize(.small)
        }
        .textFieldStyle(.roundedBorder)
        .padding(8)
        .onAppear { isFocused = true }
    }

    private var isEmpty: Bool { url.allSatisfy(\.isWhitespace) }

    private func perform() {
        guard !isEmpty else { return }
        submit(url, title)
        close()
    }
}

// MARK: Logs

private struct LogTable: View {
    let entries: [LogEntry]
    let appearance: AppearanceConfiguration

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row { Text("Timestamp") } from: { Text("From") } detail: { Text("Detail") }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Divider()
            if entries.isEmpty {
                Text("まだ記録がありません").font(.callout).foregroundStyle(.tertiary).padding(8)
            }
            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                row {
                    Text(entry.timestamp).monospacedDigit().foregroundStyle(.secondary)
                } from: {
                    Text(entry.from)
                } detail: {
                    Text(Self.styled(entry.detail))
                }
                .font(.system(size: 11))
                .background(index.isMultiple(of: 2) ? AnyShapeStyle(.clear) : AnyShapeStyle(.quinary.opacity(0.5)))
                .accessibilityElement(children: .combine)
            }
        }
        .textSelection(.enabled)
        .background(Color(nsColor: appearance.field), in: .rect(cornerRadius: 6))
        .clipShape(.rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
    }

    private func row(
        @ViewBuilder timestamp: () -> some View, @ViewBuilder from: () -> some View, @ViewBuilder detail: () -> some View
    ) -> some View {
        let timestamp = timestamp().lineLimit(1).frame(width: 104, alignment: .leading)
        let from = from().lineLimit(1).truncationMode(.tail)
        let detail = detail().fixedSize(horizontal: false, vertical: true)
        // 欄が狭くて内容が読めなくなるときは、内容を次の段に置く。
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                timestamp
                from.frame(width: 60, alignment: .leading)
                detail.frame(idealWidth: 100, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    timestamp
                    from.frame(maxWidth: .infinity, alignment: .leading)
                }
                detail.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    /// リンクや `コード` などの、行の中の記法だけを装飾する。
    private static func styled(_ detail: String) -> AttributedString {
        (try? AttributedString(markdown: detail, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(detail)
    }
}

// MARK: Note

private struct NoteTabs: View {
    let model: AppModel
    @State private var deleting: Int?
    private var editor: EditorController { model.editor }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(Array(editor.notes.enumerated()), id: \.offset) { index, note in tab(index, note) }
                    }
                }
                .scrollIndicators(.never)
                Button("Noteを追加", systemImage: "plus") { Task { await editor.addNote() } }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Noteを追加")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.trailing, 12)
            // 選んだタブが線を隠して下の欄とつながるように、線はタブの後ろに引く。
            .background(alignment: .bottom) { Divider() }
            NotePane(model: model, pane: editor.note)
            PaneError(pane: editor.note, appearance: model.appearance).padding(8)
        }
        .alert(
            "「\(deleting.map(title) ?? "")」を削除しますか？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting
        ) { index in
            Button("削除", role: .destructive) { Task { await editor.deleteNote(index) } }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in Text("Noteの内容は元に戻せません。") }
    }

    private func title(_ index: Int) -> String {
        editor.notes.indices.contains(index) ? editor.notes[index].title ?? "無題" : ""
    }

    @ViewBuilder private func tab(_ index: Int, _ note: TaskNote) -> some View {
        let isSelected = index == editor.noteIndex
        let button = Button { Task { await editor.selectNote(index) } } label: {
            HStack(spacing: 4) {
                if note.isAIGenerated { Image(nsImage: .robot).resizable().frame(width: 13, height: 13).foregroundStyle(.secondary) }
                Text(note.title ?? "無題").lineLimit(1)
            }
            .foregroundStyle(isSelected ? .primary : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background {
                if isSelected {
                    Color(nsColor: model.appearance.background)
                    TabOutline(isFirst: index == 0).stroke(Color(nsColor: .separatorColor))
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(note.isAIGenerated ? "AIが書いたNote" : "")
        if index == 0 {
            button
        } else {
            button
                .draggable(NoteDrag.text(index, in: editor.document))
                .dropDestination(for: String.self) { items, _ in
                    guard let source = items.first.flatMap({ NoteDrag.index($0, in: editor.document) }), source != index else { return false }
                    Task { await editor.moveNote(source, to: index) }
                    return true
                }
                .contextMenu {
                    Button("左へ移動") { Task { await editor.moveNote(index, to: index - 1) } }.disabled(index == 1)
                    Button("右へ移動") { Task { await editor.moveNote(index, to: index + 1) } }.disabled(index == editor.notes.count - 1)
                    Divider()
                    Button("削除", role: .destructive) {
                        if note.hasContent || isSelected && editor.note.isDirty { deleting = index } else { Task { await editor.deleteNote(index) } }
                    }
                }
        }
    }
}

/// 上の角を少し丸めた、下の辺のないタブの輪郭。左端のタブでは、左右の欄の境目の線が左の辺を兼ねる。
private struct TabOutline: Shape {
    let isFirst: Bool

    func path(in rect: CGRect) -> Path {
        let radius = 3.0, left = rect.minX + 0.5, right = rect.maxX - 0.5, top = rect.minY + 0.5
        return Path { path in
            if isFirst {
                path.move(to: CGPoint(x: rect.minX, y: top))
            } else {
                path.move(to: CGPoint(x: left, y: rect.maxY))
                path.addArc(tangent1End: CGPoint(x: left, y: top), tangent2End: CGPoint(x: right, y: top), radius: radius)
            }
            path.addArc(tangent1End: CGPoint(x: right, y: top), tangent2End: CGPoint(x: right, y: rect.maxY), radius: radius)
            path.addLine(to: CGPoint(x: right, y: rect.maxY))
        }
    }
}

/// 並べ替えで運ぶ文字列。ほかから落とされた文字と区別する。
private enum NoteDrag {
    private static func prefix(_ document: EditorDocument?) -> String {
        if case .task(let id) = document { "todd-note:\(id):" } else { "todd-note::" }
    }

    static func text(_ index: Int, in document: EditorDocument?) -> String { prefix(document) + String(index) }
    static func index(_ text: String, in document: EditorDocument?) -> Int? {
        text.hasPrefix(prefix(document)) ? Int(text.dropFirst(prefix(document).count)) : nil
    }
}
