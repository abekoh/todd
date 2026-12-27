import AppKit
import SwiftUI
import ToddCore

extension NSPasteboard.PasteboardType {
    static let toddTimeline = NSPasteboard.PasteboardType("dev.todd.timeline")
}

struct TimelineView: View {
    let model: AppModel
    let hide: () -> Void
    private var timeline: TimelineController { model.timeline }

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
            ForEach(timeline.changedPlugins) { plugin in
                let configuration = timeline.configuration(of: plugin)
                VStack(alignment: .leading, spacing: 6) {
                    Label("\(plugin.name)の設定が変わったため、取得を止めています", systemImage: "hand.raised.fill")
                    settings(configuration, plugin)
                    HStack {
                        Button("この設定で再開") { timeline.approve(plugin, configuration) }
                        Button("無効にする") { timeline.disable(plugin) }
                    }
                    .controlSize(.small)
                }
                .font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func settings(_ configuration: PluginConfiguration, _ plugin: Plugin) -> some View {
        Text(TimelineController.describe(configuration, for: plugin))
            .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
    }

    private var header: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    tab(.all, "All")
                    tab(.favorites, "お気に入り", symbol: "star.fill")
                    ForEach(timeline.enabledPlugins) { tab(.plugin($0.id), $0.name, symbol: $0.manifest.icon) }
                }
                .frame(maxHeight: .infinity)
            }
            .scrollIndicators(.never)
            if timeline.fetching.isEmpty {
                Button("すぐに取得", systemImage: "arrow.clockwise") { timeline.fetchNow() }
                    .help("すぐに取得").disabled(timeline.enabledPlugins.isEmpty)
            } else {
                ProgressView().controlSize(.small).help("取得中")
            }
            Button("タイムラインを隠す", systemImage: "sidebar.right", action: hide).help("タイムラインを隠す")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: 40)
    }

    private func tab(_ filter: TimelineFilter, _ name: String, symbol: String? = nil) -> some View {
        let isSelected = timeline.filter == filter
        return Button { timeline.filter = filter } label: {
            Group {
                if let symbol { Image(systemName: symbol) } else { Text(name) }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var content: some View {
        if !timeline.visible.isEmpty {
            TimelineTable(model: model, entries: timeline.visible)
        } else if timeline.enabledPlugins.isEmpty, timeline.changedPlugins.isEmpty {
            ContentUnavailableView {
                Label("プラグインが有効になっていません", systemImage: "puzzlepiece.extension")
            } description: {
                Text(timeline.catalog.plugins.isEmpty ? "使えるプラグインがありません" : "有効にすると、取得した内容をこのMacに保存します")
            } actions: {
                ForEach(timeline.disabledPlugins) { plugin in
                    let configuration = timeline.configuration(of: plugin)
                    VStack(spacing: 6) {
                        settings(configuration, plugin)
                        Button("この設定で\(plugin.name)を有効にする") { timeline.approve(plugin, configuration) }
                    }
                }
            }
        } else if timeline.filter == .favorites {
            ContentUnavailableView("お気に入りはありません", systemImage: "star")
        } else if !timeline.fetching.isEmpty {
            ProgressView("取得中").controlSize(.small)
        } else {
            ContentUnavailableView("項目はありません", systemImage: "tray")
        }
    }
}

/// ツリーや編集欄へのドラッグを細かく扱うため、AppKitの表で作る。
struct TimelineTable: NSViewRepresentable {
    let model: AppModel
    let entries: [TimelineEntry]

    func makeCoordinator() -> TimelineCoordinator { TimelineCoordinator(model: model) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(entries) }
}

@MainActor
final class TimelineCoordinator: NSObject {
    let scrollView = NSScrollView()
    let table = NSTableView()
    private let model: AppModel
    private var entries: [TimelineEntry] = []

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
        table.doubleAction = #selector(openClicked)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setAccessibilityLabel("タイムライン")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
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
        table.reloadData()
        if let selected, let row = entries.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
        if let anchor, let row = entries.firstIndex(where: { $0.id == anchor }) {
            table.scroll(NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset))
        }
    }

    private func entry(at row: Int) -> TimelineEntry? { entries.indices.contains(row) ? entries[row] : nil }

    @objc private func openClicked() { entry(at: table.clickedRow).map(open) }

    private func open(_ entry: TimelineEntry) {
        if let url = entry.url.flatMap(URL.init(string:)) { model.openLink(url) }
    }
}

extension TimelineCoordinator: NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("entry")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? TimelineCell ?? TimelineCell()
        cell.identifier = identifier
        let entry = entries[row]
        cell.show(entry, icon: model.timeline.catalog[entry.plugin]?.manifest.icon ?? "tray") { [model] in
            model.timeline.toggleFavorite(entry)
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        let entry = entries[row]
        let item = NSPasteboardItem()
        item.setString(entry.id, forType: .toddTimeline)
        // 詳細の編集欄に落とすと、リンクとして入る。
        item.setString(entry.url.map { TaskBody.link(url: $0, title: entry.title) } ?? entry.title, forType: .string)
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let entry = entry(at: table.clickedRow) else { return }
        let model = model
        if entry.url != nil {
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

/// 件名、送信者と時刻、抜粋を3行で並べた行
final class TimelineCell: NSTableCellView {
    private let icon = NSImageView()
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
        detail.textColor = .secondaryLabelColor
        summary.textColor = .secondaryLabelColor
        for label in [title, detail, summary] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        icon.contentTintColor = .secondaryLabelColor
        star.isBordered = false
        star.imagePosition = .imageOnly
        star.target = self
        star.action = #selector(toggleFavorite)
        let texts = NSStackView(views: [title, detail, summary])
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
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
            star.trailingAnchor.constraint(equalTo: trailingAnchor),
            star.widthAnchor.constraint(equalToConstant: 20),
            star.centerYAnchor.constraint(equalTo: title.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    func show(_ entry: TimelineEntry, icon symbol: String, toggle: @escaping () -> Void) {
        self.toggle = toggle
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: entry.plugin)
            ?? NSImage(systemSymbolName: "tray", accessibilityDescription: entry.plugin)
        title.stringValue = entry.title
        detail.stringValue = [entry.task == nil ? nil : "✓ タスクにした", entry.author, Self.time(entry.occurredAt)]
            .compactMap(\.self).joined(separator: " ・ ")
        summary.stringValue = entry.summary.replacing("\n", with: " ")
        toolTip = [entry.title, entry.summary].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let label = entry.isFavorite ? "お気に入りを外す" : "お気に入りにする"
        star.image = NSImage(systemSymbolName: entry.isFavorite ? "star.fill" : "star", accessibilityDescription: label)
        star.contentTintColor = entry.isFavorite ? .systemYellow : .tertiaryLabelColor
        star.toolTip = label
    }

    static func time(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%d:%02d", parts.hour!, parts.minute!)
        return calendar.isDateInToday(date) ? time : "\(parts.month!)/\(parts.day!) \(time)"
    }

    @objc private func toggleFavorite() { toggle() }
}
