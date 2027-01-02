import AppKit
import SwiftUI
import ToddCore

extension TimelineEntry {
    static let taskSymbol = "checkmark.square"
}

extension NSPasteboard.PasteboardType {
    static let toddTimeline = NSPasteboard.PasteboardType("dev.todd.timeline")
}

struct TimelineView: View {
    let model: AppModel
    let hide: () -> Void
    @State private var pull = Pull()
    private var timeline: TimelineController { model.timeline }

    init(model: AppModel, hide: @escaping () -> Void) {
        (self.model, self.hide) = (model, hide)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ForEach(timeline.enabledPlugins) { plugin in
                if let error = timeline.error(of: plugin) {
                    HStack(alignment: .top) {
                        Label("\(plugin.name): \(error)", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).lineLimit(4).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("エラーを閉じる", systemImage: "xmark") { timeline.dismissError(of: plugin) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("エラーを閉じる")
                    }
                    .padding(10)
                    Divider()
                }
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(model.appearance.textStyle)
        .background(Color(nsColor: model.appearance.background))
    }

    private func settings(_ configuration: PluginConfiguration, _ plugin: Plugin) -> some View {
        Text(plugin.describe(configuration))
            .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
    }

    private var header: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal) {
                TimelineTabStrip(model: model)
                    .background(WindowMoveBlocker())
                    .frame(maxHeight: .infinity)
            }
            .scrollIndicators(.never)
            // オーナーが始めた更新は、一覧の上端に出す。
            if !timeline.fetching.isEmpty, !timeline.isRefreshing {
                ProgressView().controlSize(.small).help("取得中")
            }
            Button("タイムラインを隠す", systemImage: "sidebar.right", action: hide).help("タイムラインを隠す")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: 40)
    }

    @ViewBuilder private var content: some View {
        if timeline.entries.isEmpty, timeline.enabledPlugins.isEmpty {
            ContentUnavailableView {
                Label("プラグインが有効になっていません", systemImage: "puzzlepiece.extension")
            } description: {
                Text(timeline.catalog.sources.isEmpty ? "使えるプラグインがありません" : "有効にすると、すべてのMacで取得を始め、内容を保存します")
            } actions: {
                // 横に並べると欄に収まらないので、縦に並べる。
                VStack(spacing: 16) {
                    ForEach(timeline.disabledPlugins) { plugin in
                        let configuration = timeline.configuration(of: plugin)
                        VStack(spacing: 6) {
                            settings(configuration, plugin)
                            if !plugin.extensionSummary.isEmpty {
                                Text(plugin.extensionSummary.joined(separator: "\n")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            Button("この設定で\(plugin.name)を有効にする") { model.enable(plugin, true) }
                        }
                    }
                }
            }
        } else {
            // 項目がなくても引き下げられるように、表は常に置く。
            TimelineTable(
                model: model, entries: timeline.visible, appearance: model.appearance,
                isRefreshing: timeline.isRefreshing, canRefresh: timeline.canRefresh, pull: $pull
            )
            .offset(y: pull.progress * RefreshIndicator.height)
            .clipped()
            .overlay { if timeline.visible.isEmpty { placeholder.allowsHitTesting(false) } }
            .overlay(alignment: .top) { RefreshIndicator(isRefreshing: timeline.isRefreshing, pull: pull, background: model.appearance.background) }
        }
    }

    @ViewBuilder private var placeholder: some View {
        if timeline.filter == .favorites {
            ContentUnavailableView("お気に入りはありません", systemImage: "star")
        } else if !timeline.fetching.isEmpty, !timeline.isRefreshing {
            ProgressView("取得中").controlSize(.small)
        } else {
            ContentUnavailableView("項目はありません", systemImage: "tray")
        }
    }
}

/// ポインタが上にある間は、ウィンドウを動かせなくする。見出しはタイトルバーの帯に重なるので、
/// そのままだと、タブのドラッグでウィンドウが動く。背景色を敷いた画面では、`mouseDownCanMoveWindow` が効かない。
struct WindowMoveBlocker: NSViewRepresentable {
    final class Tracker: NSView {
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { window?.isMovable = false }
        override func mouseExited(with event: NSEvent) { window?.isMovable = true }

        /// ポインタが上にあるまま消えると、`mouseExited` が届かない。
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            window?.isMovable = true
            super.viewWillMove(toWindow: newWindow)
        }
    }

    func makeNSView(context: Context) -> Tracker { Tracker() }
    func updateNSView(_ view: Tracker, context: Context) {}
}

/// 絞り込みのタブ。TODDとプラグインのタブは、ドラッグで並べ替える。
private struct TimelineTabStrip: View {
    let model: AppModel
    @State private var frames: [String: CGRect] = [:]
    @State private var dragged: (id: String, offset: CGFloat)?
    private var timeline: TimelineController { model.timeline }
    private var tabs: [String] { timeline.tabs }
    private static let space = "timelineTabs"

    var body: some View {
        HStack(spacing: 2) {
            tab(.all, "All") { Text("All") }
            tab(.favorites, "お気に入り") { Image(systemName: "star.fill") }
            ForEach(tabs, id: \.self) { id in
                movableTab(id)
                    .offset(x: dragged?.id == id ? dragged?.offset ?? 0 : 0)
                    // offsetの外で測り、ドラッグ中のずれを含めない。
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { frames[id] = $0 }
                    .zIndex(dragged?.id == id ? 1 : 0)
                    .highPriorityGesture(reorder(id))
            }
        }
        .coordinateSpace(.named(Self.space))
    }

    private func reorder(_ id: String) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
            .onChanged {
                // ブラウザーのタブと同じく、掴んだタブを開く。
                timeline.filter = .plugin(id)
                dragged = (id, $0.translation.width)
            }
            .onEnded { drag in
                dragged = nil
                // 列から上下に大きく外れて離せば、取り消す。
                guard let frame = frames[id], abs(drag.location.y - frame.midY) < 40 else { return }
                let distance = { (tab: String) in abs((frames[tab]?.midX ?? .infinity) - drag.location.x) }
                if let target = tabs.min(by: { distance($0) < distance($1) }) { model.moveTimelineTab(id, to: target) }
            }
    }

    /// TODDかプラグインのタブ
    @ViewBuilder private func movableTab(_ id: String) -> some View {
        if let plugin = timeline.enabledPlugins.first(where: { $0.id == id }) {
            tab(.plugin(id), plugin.name) { PluginIcon(plugin: plugin) }
        } else {
            tab(.plugin(id), "TODD") { Image(systemName: TimelineEntry.taskSymbol) }
        }
    }

    private func tab(_ filter: TimelineFilter, _ name: String, @ViewBuilder label: () -> some View) -> some View {
        let isSelected = timeline.filter == filter
        let label = label()
        return Button { timeline.filter = filter } label: {
            label
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
                .contentShape(.rect)
        }
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 一覧の先頭からさらに引き下げた量。
/// AppKitの一覧は、指の動きの15分の1ほどしか下がらないので、一覧のずれではなく指の動きで測る。
struct Pull: Equatable {
    /// 離すと更新が始まる量
    static let threshold: CGFloat = 150
    private(set) var distance: CGFloat = 0

    var progress: CGFloat { min(1, distance / Self.threshold) }
    var isReady: Bool { distance >= Self.threshold }

    /// 引き下げすぎたあとでも、少し戻せば取り消せるように、量に上限を設ける。
    mutating func move(_ delta: CGFloat) { distance = min(max(0, distance + delta), Self.threshold * 1.3) }
}

/// 一覧の上端に出す、引き下げの矢印と、更新中の表示
struct RefreshIndicator: View {
    nonisolated static let height: CGFloat = 32
    let isRefreshing: Bool
    let pull: Pull
    let background: NSColor

    var body: some View {
        if isRefreshing || pull.distance > 0 {
            Group {
                if isRefreshing {
                    ProgressView().controlSize(.small).accessibilityLabel("更新中")
                } else {
                    Image(systemName: "arrow.down")
                        .fontWeight(.semibold)
                        .foregroundStyle(pull.isReady ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .rotationEffect(.degrees(pull.isReady ? 180 : 0))
                        .animation(.easeOut(duration: 0.15), value: pull.isReady)
                        .accessibilityLabel(pull.isReady ? "離すと更新" : "引き下げて更新")
                }
            }
            .frame(width: 24, height: 24)
            // 一覧の途中を読んでいるときは、項目の上に重なる。
            .background(Color(nsColor: background), in: .circle)
            .frame(height: Self.height)
            .opacity(isRefreshing ? 1 : pull.progress)
            .allowsHitTesting(false)
        }
    }
}

/// ツリーや編集欄へのドラッグを細かく扱うため、AppKitの表で作る。
struct TimelineTable: NSViewRepresentable {
    let model: AppModel
    let entries: [TimelineEntry]
    let appearance: AppearanceConfiguration
    let isRefreshing: Bool
    let canRefresh: Bool
    @Binding var pull: Pull

    func makeCoordinator() -> TimelineCoordinator { TimelineCoordinator(model: model) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.appearance = appearance
        context.coordinator.update(entries)
        context.coordinator.scrollView.isRefreshing = isRefreshing
        context.coordinator.scrollView.canRefresh = canRefresh
        context.coordinator.scrollView.pullChanged = { next in
            // 離したときは、隙間をなめらかに閉じる。更新が始まるときは、更新中の余白に置き換わる。
            withAnimation(next.distance == 0 && !model.timeline.isRefreshing ? .easeOut(duration: 0.2) : nil) { pull = next }
        }
    }
}

/// 先頭からさらに引き下げて離すと、更新を始める。
final class TimelineScrollView: NSScrollView {
    var canRefresh = true
    var refresh: () -> Void = {}
    var pullChanged: (Pull) -> Void = { _ in }
    private(set) var pull = Pull() { didSet { if pull != oldValue { pullChanged(pull) } } }

    /// 更新している間は、上端の表示の分だけ一覧を下げる。途中を読んでいるときは動かさない。
    var isRefreshing = false {
        didSet {
            guard isRefreshing != oldValue else { return }
            let position = contentView.bounds.origin
            // 余白を変えると、AppKitが位置もずらすので、決めた位置に戻す。
            contentInsets.top = isRefreshing ? RefreshIndicator.height : 0
            contentView.scroll(to: NSPoint(x: position.x, y: position.y <= 0 ? -contentInsets.top : position.y))
            reflectScrolledClipView(contentView)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let position = contentView.bounds.minY
        super.scrollWheel(with: event)
        track(event.phase, delta: event.scrollingDeltaY, position: position)
    }

    /// `position` は、動かす前のスクロール位置。慣性のイベントは `phase` が空なので、数えない。
    func track(_ phase: NSEvent.Phase, delta: CGFloat, position: CGFloat) {
        if phase.contains(.ended) {
            let isReady = pull.isReady
            if isReady { refresh() }
            pull = Pull()
        } else if !phase.isDisjoint(with: [.began, .cancelled]) || !canRefresh || isRefreshing {
            pull = Pull()
        } else if phase.contains(.changed) {
            // 先頭に届くまでの動きは、引き下げた量に含めない。
            pull.move(pull.distance > 0 ? delta : delta - max(0, position))
        }
    }
}

final class TimelineTableView: NSTableView {
    /// マウスを押してから離すまでの処理を包む。
    var trackMouse: (() -> Void) -> Void = { $0() }

    override func mouseDown(with event: NSEvent) { trackMouse { super.mouseDown(with: event) } }
}

@MainActor
final class TimelineCoordinator: NSObject {
    let scrollView = TimelineScrollView()
    let table = TimelineTableView()
    var appearance = AppearanceConfiguration() { didSet { if appearance != oldValue { AccentRowView.apply(appearance, to: table) } } }
    private let model: AppModel
    private var entries: [TimelineEntry] = []
    /// 縦に広げて、詳細を見せている項目
    private(set) var expanded: String?
    /// 広げると行がずれるので、ダブルクリックの対象は1回目のクリックで決める。
    private var lastClicked: String?
    /// マウスを押した時点で広げていた項目。選択の通知とクリックの通知は続けて届くので、クリックの前の状態を覚えておく。
    private var expandedBeforeClick: String?
    private var isTracking = false
    private var isUpdating = false
    /// 広げた行の高さを測るためだけに使う。
    private let measure = TimelineCell()

    init(model: AppModel) {
        self.model = model
        super.init()
        let column = NSTableColumn(identifier: .init("entry"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 62
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.trackMouse = { [weak self] track in
            guard let self else { return track() }
            expandedBeforeClick = expanded
            isTracking = true
            track()
            isTracking = false
        }
        table.action = #selector(rowClicked)
        table.doubleAction = #selector(openClicked)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setAccessibilityLabel("タイムライン")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.automaticallyAdjustsContentInsets = false
        // 項目が少なくても、なくても引き下げられるようにする。
        scrollView.verticalScrollElasticity = .allowed
        scrollView.refresh = { [model] in model.timeline.refresh() }
        scrollView.drawsBackground = false
    }

    /// 新しい項目が上に増えても、選択と読んでいる位置を保つ。
    func update(_ next: [TimelineEntry]) {
        guard next != entries else { return }
        let selected = entry(at: table.selectedRow)?.id
        let top = table.rows(in: scrollView.contentView.bounds).location
        let anchor = scrollView.contentView.bounds.minY > 1 ? entry(at: top)?.id : nil
        let offset = scrollView.contentView.bounds.minY - table.rect(ofRow: top).minY
        entries = next
        if expanded.flatMap(row(of:)) == nil { expanded = nil }
        isUpdating = true
        table.reloadData()
        table.selectRowIndexes(selected.flatMap(row(of:)).map { [$0] } ?? [], byExtendingSelection: false)
        isUpdating = false
        if let anchor, let row = row(of: anchor) {
            table.scroll(NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset))
        }
    }

    private func entry(at row: Int) -> TimelineEntry? { entries.indices.contains(row) ? entries[row] : nil }

    private func row(of id: String) -> Int? { entries.firstIndex { $0.id == id } }

    @objc private func rowClicked() { click(entry(at: table.clickedRow)?.id) }

    /// クリックした項目を広げる。広げてある項目なら閉じる。
    func click(_ id: String?) {
        lastClicked = id
        if let id, id == expandedBeforeClick { table.deselectAll(nil) }
        expand(entry(at: table.selectedRow)?.id)
    }

    @objc private func openClicked() {
        guard let row = lastClicked.flatMap(row(of:)) else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        expand(entries[row].id)
        open(entries[row])
    }

    /// 前に広げた項目が上で閉じても、選んだ項目の画面での位置をなるべく変えない。
    private func expand(_ id: String?) {
        guard id != expanded else { return }
        let rows = [expanded, id].compactMap { $0.flatMap(row(of:)) }
        let target = id.flatMap(row(of:)) ?? rows.first
        let offset = target.map { scrollView.contentView.bounds.minY - table.rect(ofRow: $0).minY }
        expanded = id
        resize(rows)
        for row in rows {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TimelineCell)?.show(entries[row], isExpanded: entries[row].id == id)
        }
        guard let target, let offset else { return }
        table.scroll(NSPoint(x: 0, y: max(-scrollView.contentInsets.top, table.rect(ofRow: target).minY + offset)))
        if id != nil { table.scrollRowToVisible(target) }
    }

    private func resize(_ rows: [Int]) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: IndexSet(rows))
        }
    }

    private func open(_ entry: TimelineEntry) {
        if let id = entry.sourceTaskID { return model.select(.task(id)) }
        if let url = entry.url.flatMap(URL.init(string:)) { model.openLink(url) }
    }
}

extension TimelineCoordinator: NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let entry = entries[row]
        guard entry.id == expanded else { return tableView.rowHeight }
        return max(tableView.rowHeight, measure.expandedHeight(entry, width: tableView.tableColumns[0].width))
    }

    /// キーボードで選んだときも広げる。マウスを押している間に広げると、
    /// 行がずれて違う項目をドラッグするので、クリックの通知を待つ。
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdating, !isTracking else { return }
        expand(entry(at: table.selectedRow)?.id)
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        if let row = expanded.flatMap(row(of:)) { resize([row]) }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { AccentRowView(accent: appearance.selection) }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("entry")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? TimelineCell ?? TimelineCell()
        cell.identifier = identifier
        let entry = entries[row]
        cell.appearanceConfiguration = appearance
        cell.show(entry, isExpanded: entry.id == expanded)
        cell.configure(entry, plugin: model.timeline.catalog[entry.plugin]) { [model] in
            model.timeline.toggleFavorite(entry)
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        let entry = entries[row]
        let item = NSPasteboardItem()
        item.setString(entry.id, forType: .toddTimeline)
        // 詳細の編集欄に落とすと、リンクとして入る。
        let link = entry.sourceTaskID.map { TaskBody.link(to: $0, title: entry.title) }
            ?? entry.url.map { TaskBody.link(url: $0, title: entry.title) }
        item.setString(link ?? entry.title, forType: .string)
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let entry = entry(at: table.clickedRow) else { return }
        let model = model
        if let id = entry.sourceTaskID {
            menu.addItem(ActionItem("タスクを表示") { model.select(.task(id)) })
        } else if entry.url != nil {
            menu.addItem(ActionItem("ブラウザーで開く") { [weak self] in self?.open(entry) })
        }
        menu.addItem(ActionItem("タスクを作成…") { model.newTask = NewTaskRequest(entry: entry) })
        if let task = entry.task, model.snapshot?[task] != nil {
            menu.addItem(ActionItem("作成したタスクを表示") { model.select(.task(task)) })
        }
        menu.addItem(ActionItem(entry.isFavorite ? "お気に入りを外す" : "お気に入りにする") { model.timeline.toggleFavorite(entry) })
        if let url = entry.url {
            menu.addItem(ActionItem("リンクをコピー") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
            })
        }
    }
}

/// 件名、送信者と時刻、抜粋を3行で並べた行。広げると、省略せずに見せる。
final class TimelineCell: NSTableCellView, ThemedCell {
    var appearanceConfiguration = AppearanceConfiguration() { didSet { if appearanceConfiguration != oldValue { applyColors() } } }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { applyColors() } } }
    private var isExpanded = false
    private var isFavorite = false
    private static let padding: CGFloat = 7
    private let texts = NSStackView()
    let icon = NSImageView()
    private var logo: NSImage?
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let summary = NSTextField(labelWithString: "")
    let star = NSButton()
    private var toggle: () -> Void = {}

    init() {
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        summary.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        for label in [title, detail, summary] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        star.isBordered = false
        star.imagePosition = .imageOnly
        star.target = self
        star.action = #selector(toggleFavorite)
        for label in [title, detail, summary] { texts.addArrangedSubview(label) }
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        for view in [icon, texts, star] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            texts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            texts.trailingAnchor.constraint(equalTo: star.leadingAnchor, constant: -6),
            texts.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding),
            star.trailingAnchor.constraint(equalTo: trailingAnchor),
            star.widthAnchor.constraint(equalToConstant: 20),
            star.centerYAnchor.constraint(equalTo: title.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    private func applyColors() {
        title.textColor = textColor
        detail.textColor = secondaryTextColor
        summary.textColor = isExpanded ? textColor : secondaryTextColor
        if let logo {
            // 選択中の行では、macOSが `contentTintColor` を使わずに画像を白くするので、色を付けた画像に替える。
            icon.image = backgroundStyle == .emphasized ? logo.filled(with: logoColor) : logo
        }
        tint(icon, logo == nil ? secondaryTextColor : logoColor)
        star.contentTintColor = isFavorite ? .systemYellow : appearanceConfiguration.palette == nil ? .tertiaryLabelColor : secondaryTextColor
    }

    func show(_ entry: TimelineEntry, isExpanded: Bool) {
        (self.isExpanded, isFavorite) = (isExpanded, entry.isFavorite)
        applyColors()
        for label in [title, detail, summary] {
            label.maximumNumberOfLines = isExpanded ? 0 : 1
            label.lineBreakMode = isExpanded ? .byWordWrapping : .byTruncatingTail
        }
        title.stringValue = entry.title
        let time = isExpanded ? entry.occurredAt.formatted(date: .long, time: .shortened) : Self.time(entry.occurredAt)
        detail.stringValue = [entry.task == nil ? nil : "✓ タスクにした", entry.author, time].compactMap(\.self).joined(separator: " ・ ")
        summary.stringValue = isExpanded ? entry.summary : entry.summary.replacing("\n", with: " ")
        summary.isHidden = isExpanded && entry.summary.isEmpty
        texts.spacing = isExpanded ? 5 : 2
        toolTip = isExpanded ? nil : [entry.title, entry.summary].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func expandedHeight(_ entry: TimelineEntry, width: CGFloat) -> CGFloat {
        show(entry, isExpanded: true)
        let width = max(80, width - 52) // アイコン、星、それぞれの余白を除いた幅
        for label in [title, detail, summary] { label.preferredMaxLayoutWidth = width }
        return ceil(texts.fittingSize.height + Self.padding * 2)
    }

    func configure(_ entry: TimelineEntry, plugin: Plugin?, toggle: @escaping () -> Void) {
        self.toggle = toggle
        logo = plugin.flatMap(PluginIcon.logo)
        icon.image = logo ?? NSImage(systemSymbolName: entry.plugin == "todd" ? TimelineEntry.taskSymbol : plugin?.manifest.icon ?? "tray", accessibilityDescription: entry.plugin)
            ?? NSImage(systemSymbolName: "tray", accessibilityDescription: entry.plugin)
        let label = entry.isFavorite ? "お気に入りを外す" : "お気に入りにする"
        star.image = NSImage(systemSymbolName: entry.isFavorite ? "star.fill" : "star", accessibilityDescription: label)
        star.toolTip = label
        applyColors()
    }

    static func time(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%d:%02d", parts.hour!, parts.minute!)
        return calendar.isDateInToday(date) ? time : "\(parts.month!)/\(parts.day!) \(time)"
    }

    @objc private func toggleFavorite() { toggle() }
}
