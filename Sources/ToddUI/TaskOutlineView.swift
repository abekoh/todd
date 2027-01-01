import AppKit
import SwiftUI
import ToddCore

extension NSPasteboard.PasteboardType {
    static let toddTask = NSPasteboard.PasteboardType("dev.todd.task")
}

/// ツリーの行。再読み込みしても同じ行には同じ実体を使い、開閉の状態を保つ。
final class OutlineRow: NSObject {
    enum Content: Equatable {
        case group(GroupDefinition, date: LocalDate?)
        case day(LocalDate)
        case task(TaskItem)
        case trash
        case trashed(DeletedTask)
    }

    let key: OutlineKey
    fileprivate(set) var content: Content
    fileprivate(set) var children: [OutlineRow] = []

    init(key: OutlineKey, content: Content) {
        self.key = key
        self.content = content
    }
}

struct TaskOutlineView: NSViewRepresentable {
    let model: AppModel
    // 値の変化でSwiftUIに更新を促すため、プロパティとして受け取る。
    let tree: [GroupNode]
    var trash: [TrashNode] = []
    let selection: OutlineKey?
    let collapsed: Set<String>
    var drafts: [String: ChatController.DraftState] = [:]
    /// 作業のAIが動いているタスク
    var working: Set<String> = []
    /// プラグインが行に出す文字
    var badges: [String: String] = [:]
    var appearance = AppearanceConfiguration()

    func makeCoordinator() -> OutlineCoordinator { OutlineCoordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.appearance = appearance
        context.coordinator.update(tree: tree, trash: trash, selection: selection, collapsed: collapsed, drafts: drafts, working: working, badges: badges)
    }
}

@MainActor
final class OutlineCoordinator: NSObject {
    let scrollView = NSScrollView()
    let outline: NSOutlineView = TaskList()
    var appearance = AppearanceConfiguration() { didSet { if appearance != oldValue { AccentRowView.apply(appearance, to: outline) } } }
    private let model: AppModel
    private var tree: [GroupNode]?
    private var trash: [TrashNode] = []
    private var drafts: [String: ChatController.DraftState] = [:]
    private var working: Set<String> = []
    private var badges: [String: String] = [:]
    private var roots: [OutlineRow] = []
    private var rows: [OutlineKey: OutlineRow] = [:]
    /// 閉じている行
    private var collapsed: Set<String>
    private var isUpdating = false
    /// 処理中のクリックで選択された行。開いているグループを、選んだだけで閉じないために使う。
    private var newlySelected: OutlineKey?

    init(model: AppModel) {
        self.model = model
        collapsed = model.collapsedRows
        super.init()

        let column = NSTableColumn(identifier: .init("title"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(toggleClickedGroup)
        outline.registerForDraggedTypes([.toddTask, .toddTimeline])
        outline.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setAccessibilityLabel("タスク")
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        (outline as? TaskList)?.deleteSelection = { [weak self] in self?.deleteSelectedTask() }

        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
    }

    func update(tree: [GroupNode], trash: [TrashNode] = [], selection: OutlineKey?, collapsed: Set<String>? = nil, drafts: [String: ChatController.DraftState] = [:], working: Set<String> = [], badges: [String: String] = [:]) {
        isUpdating = true
        defer { isUpdating = false }
        let collapsed = collapsed ?? model.collapsedRows, isFolded = collapsed != self.collapsed
        self.collapsed = collapsed
        if tree != self.tree || trash != self.trash || drafts != self.drafts || working != self.working || badges != self.badges {
            self.tree = tree
            self.trash = trash
            self.drafts = drafts
            self.working = working
            self.badges = badges
            rebuild(tree)
            outline.reloadData()
            restoreExpansion(roots)
        } else if isFolded {
            restoreExpansion(roots)
        }
        select(selection)
    }

    private func rebuild(_ tree: [GroupNode]) {
        var next: [OutlineKey: OutlineRow] = [:]
        func row(_ key: OutlineKey, _ content: OutlineRow.Content, _ children: [OutlineRow]) -> OutlineRow {
            let row = rows[key] ?? OutlineRow(key: key, content: content)
            row.content = content
            row.children = children
            next[key] = row
            return row
        }
        func task(_ node: TaskNode) -> OutlineRow {
            row(.task(node.item.id), .task(node.item), node.subtasks.map { row(.task($0.id), .task($0), []) })
        }
        roots = tree.map { node in
            let days = node.days.map { day in row(.day(day.date), .day(day.date), day.tasks.map(task)) }
            return row(.group(node.group.id), .group(node.group, date: node.date), days + node.tasks.map(task))
        }
        func trashed(_ task: DeletedTask, _ children: [OutlineRow] = []) -> OutlineRow {
            row(.trashed(task.id), .trashed(task), children)
        }
        roots.append(row(.trash, .trash, trash.map { node in trashed(node.task, node.subtasks.map { trashed($0) }) }))
        rows = next
    }

    private func restoreExpansion(_ rows: [OutlineRow]) {
        for row in rows where !row.children.isEmpty {
            if collapsed.contains(row.key.storageKey) != (row.key == .trash) {
                outline.collapseItem(row)
            } else {
                outline.expandItem(row)
                restoreExpansion(row.children)
            }
        }
    }

    private func deleteSelectedTask() {
        guard case .task(let task) = (outline.item(atRow: outline.selectedRow) as? OutlineRow)?.content else { return }
        model.delete(task.id)
    }

    private func select(_ key: OutlineKey?) {
        guard let key, let row = rows[key] else { return outline.deselectAll(nil) }
        var index = outline.row(forItem: row)
        if index < 0 {
            // リンクやCLIで選ばれた行が、閉じた行の中にある。
            for ancestor in ancestors(of: row, in: roots) ?? [] { outline.expandItem(ancestor) }
            index = outline.row(forItem: row)
        }
        guard index >= 0, outline.selectedRow != index else { return }
        outline.selectRowIndexes([index], byExtendingSelection: false)
        outline.scrollRowToVisible(index)
    }

    private func ancestors(of target: OutlineRow, in rows: [OutlineRow]) -> [OutlineRow]? {
        for row in rows {
            if row === target { return [] }
            if let path = ancestors(of: target, in: row.children) { return [row] + path }
        }
        return nil
    }

    /// グループと完了日は、名前のクリックでも開閉する。タスクは選択だけを行う。
    /// ほかの行から移ってきたクリックでは、開いているグループを閉じない。
    /// 「>」のクリックはNSOutlineViewが処理し、このactionは呼ばれない。
    @objc func toggleClickedGroup() { toggleGroup(atRow: outline.clickedRow) }

    func toggleGroup(atRow index: Int) {
        let selectedByThisClick = newlySelected
        newlySelected = nil
        guard let row = outline.item(atRow: index) as? OutlineRow, !row.children.isEmpty else { return }
        switch row.key {
        case .task, .trashed: return
        case .group, .day, .trash: break
        }
        if !outline.isItemExpanded(row) {
            outline.expandItem(row)
        } else if selectedByThisClick != row.key {
            outline.collapseItem(row)
        }
    }

    private func setCollapsed(_ notification: Notification, _ isCollapsed: Bool) {
        guard !isUpdating, let row = notification.userInfo?["NSObject"] as? OutlineRow else { return }
        let key = row.key.storageKey, isStored = isCollapsed != (row.key == .trash)
        guard isStored != collapsed.contains(key) else { return }
        if isStored { collapsed.insert(key) } else { collapsed.remove(key) }
        model.setRow(key, isStored: isStored)
    }
}

extension OutlineCoordinator: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? OutlineRow)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? OutlineRow)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? OutlineRow)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard case .task(let task) = (item as? OutlineRow)?.content, badges[task.id] != nil else { return outlineView.rowHeight }
        return outlineView.rowHeight + 12
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { AccentRowView(accent: appearance.selection) }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? OutlineRow else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("row")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: nil) as? OutlineCell ?? OutlineCell()
        cell.identifier = identifier
        cell.appearanceConfiguration = appearance
        cell.show(row.content, model: model, drafts: drafts, working: working, badges: badges)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdating else { return }
        let key = (outline.item(atRow: outline.selectedRow) as? OutlineRow)?.key
        // 矢印キーで選んだ行は、次のクリックの時点ではすでに選択済みとして扱う。
        newlySelected = NSApp?.currentEvent?.type == .keyDown ? nil : key
        model.select(key)
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        setCollapsed(notification, false)
        // ゴミ箱は閉じて始まり、中の開閉を戻せていないので、開いたときに戻す。
        if !isUpdating, let row = notification.userInfo?["NSObject"] as? OutlineRow, row.key == .trash { restoreExpansion(row.children) }
    }
    func outlineViewItemDidCollapse(_ notification: Notification) { setCollapsed(notification, true) }

    // MARK: ドラッグ・アンド・ドロップ

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        let pasteboardItem = NSPasteboardItem()
        if case .trashed(let task) = (item as? OutlineRow)?.content {
            // 元に戻すためのドラッグなので、本文にリンクとして落とせないようにする。
            pasteboardItem.setString(task.id, forType: .toddTask)
            return pasteboardItem
        }
        guard case .task(let task) = (item as? OutlineRow)?.content else { return nil }
        pasteboardItem.setString(task.id, forType: .toddTask)
        // 詳細の編集欄に落とすと、リンクとして入る。
        pasteboardItem.setString(TaskBody.link(to: task.id, title: task.title), forType: .string)
        return pasteboardItem
    }

    private func timelineEntry(_ info: any NSDraggingInfo) -> TimelineEntry? {
        info.draggingPasteboard.string(forType: .toddTimeline).flatMap(model.timeline.entry)
    }

    private func linkTarget(_ item: Any?, _ index: Int) -> TaskItem? {
        guard index == NSOutlineViewDropOnItemIndex, case .task(let task) = (item as? OutlineRow)?.content else { return nil }
        return task
    }

    func drop(_ entry: TimelineEntry, on task: TaskItem?) {
        if let task { model.addLink(entry, to: task.id) } else { model.newTask = NewTaskRequest(entry: entry) }
    }

    private func plan(_ info: any NSDraggingInfo, _ item: Any?, _ index: Int) -> (id: String, plan: DropPlan)? {
        guard let id = info.draggingPasteboard.string(forType: .toddTask), let snapshot = model.snapshot,
              let row = item as? OutlineRow, let tree,
              let plan = DropPlan(
                dragging: id, onto: row.key, at: index == NSOutlineViewDropOnItemIndex ? nil : index,
                in: snapshot, tree: tree, trash: model.deletedTasks
              )
        else { return nil }
        return (id, plan)
    }

    func outlineView(
        _ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int
    ) -> NSDragOperation {
        if let entry = timelineEntry(info) {
            // タスクの上ならリンクを加え、それ以外なら、ツリー全体を落とす先として新しいタスクを作る。
            if linkTarget(item, index) == nil { outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex) }
            return entry.url == nil && entry.sourceTaskID == nil && linkTarget(item, index) != nil ? [] : .copy
        }
        guard let drop = plan(info, item, index)?.plan else { return [] }
        // ゴミ箱の中には並べる場所を選べないので、ゴミ箱の行を示す。
        if drop.destination == .trash { outlineView.setDropItem(rows[.trash], dropChildIndex: NSOutlineViewDropOnItemIndex) }
        return .move
    }

    func outlineView(
        _ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int
    ) -> Bool {
        if let entry = timelineEntry(info) {
            drop(entry, on: linkTarget(item, index))
            return true
        }
        guard let (id, plan) = plan(info, item, index) else { return false }
        model.perform(plan, moving: id)
        return true
    }
}

extension OutlineCoordinator: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow >= 0 ? outline.item(atRow: outline.clickedRow) as? OutlineRow : nil
        switch row?.content {
        case .task(let item): addTaskItems(item, to: menu)
        case .group(let group, _):
            if case .custom = group.id {
                menu.addItem(ActionItem("名前を変更…") { [model] in model.groupName = GroupNameRequest(group: group) })
                menu.addItem(ActionItem("グループを削除") { [model] in model.deleteGroup(group.id) })
                menu.addItem(.separator())
            }
            addGroupItem(to: menu)
        case .day, nil: addGroupItem(to: menu)
        case .trash: addEmptyTrashItem(to: menu)
        case .trashed(let task):
            menu.addItem(ActionItem("元に戻す") { [model] in model.restore(task.id) })
            menu.addItem(ActionItem("完全に削除…") { [model] in model.pendingPurge = .task(task) })
            menu.addItem(.separator())
            addEmptyTrashItem(to: menu)
        }
    }

    private func addEmptyTrashItem(to menu: NSMenu) {
        guard !model.deletedTasks.isEmpty else { return }
        menu.addItem(ActionItem("ゴミ箱を空にする…") { [model] in model.pendingPurge = .all })
    }

    private func addGroupItem(to menu: NSMenu) {
        menu.addItem(ActionItem("グループを追加…") { [model] in model.groupName = GroupNameRequest() })
    }

    private func addTaskItems(_ item: TaskItem, to menu: NSMenu) {
        let model = model
        if item.isDone {
            menu.addItem(ActionItem("完了を取り消す") { model.reopen(item.id) })
        } else {
            menu.addItem(ActionItem("完了にする…") { model.complete(item) })
            if item.parent == nil {
                menu.addItem(ActionItem("サブタスクを追加…") { model.newTask = NewTaskRequest(parent: item) })
            }
            let waiting = NSMenu()
            for state in [nil] + WaitingState.allCases.map(Optional.some) {
                let entry = ActionItem(state?.label ?? "なし") { model.setWaiting(item.id, state) }
                entry.state = item.waiting == state ? .on : .off
                waiting.addItem(entry)
            }
            menu.addItem(submenu("待ち状態", waiting))
        }
        let types = NSMenu()
        for type in model.snapshot?.configuration.types ?? [] {
            let entry = ActionItem(type.name) { model.setType(item.id, type.id) }
            entry.image = NSImage(systemSymbolName: type.icon, accessibilityDescription: nil)
            entry.state = item.type == type.id ? .on : .off
            types.addItem(entry)
        }
        menu.addItem(submenu("種類", types))
        menu.addItem(.separator())
        menu.addItem(ActionItem("リンクをコピー") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(TaskBody.link(to: item.id, title: item.title), forType: .string)
        })
        menu.addItem(ActionItem("削除") { model.delete(item.id) })
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}

/// ツリーにフォーカスがあるときだけ、⌘Deleteを削除として受ける。
///
/// メニューのショートカットにすると、本文の編集中の文字の削除まで奪ってしまう。
final class TaskList: NSOutlineView {
    var deleteSelection: () -> Void = {}

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.specialKey == .delete,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
        else { return super.performKeyEquivalent(with: event) }
        deleteSelection()
        return true
    }
}

/// クロージャを実行するメニュー項目
final class ActionItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    @objc private func run() {
        let handler = handler
        MainActor.assumeIsolated { handler() }
    }
}

extension WaitingState {
    var label: String {
        switch self {
        case .ai: "AI待ち"
        case .others: "他人待ち"
        case .owner: "オーナー待ち"
        }
    }

    /// 待ち状態の記号。AIは、AIのNoteと同じロボットで表す。
    var image: NSImage {
        let image = switch self {
        case .ai: NSImage.robot
        case .others: NSImage(systemSymbolName: "person.badge.clock", accessibilityDescription: nil)
        case .owner: NSImage(systemSymbolName: "exclamationmark.bubble.fill", accessibilityDescription: nil)
        }
        guard let result = image?.copy() as? NSImage else { return NSImage() }
        result.accessibilityDescription = label
        return result
    }
}

extension WaitingState? {
    /// AIが動いていれば、記号の代わりに進行中の表示を出すか。ほかの理由で待っているなら、そちらを優先する。
    func showsProgress(isWorking: Bool) -> Bool { isWorking && (self == nil || self == .ai) }

    /// 見出しの×で「なし」に変えられるか。進行中の表示は「なし」にしても残るので、その間は出さない。
    func canClear(isWorking: Bool) -> Bool { self != nil && !showsProgress(isWorking: isWorking) }
}

/// 種類のアイコン、名前、待ち状態のアイコンを並べた行
final class OutlineCell: NSTableCellView, ThemedCell {
    var appearanceConfiguration = AppearanceConfiguration() { didSet { if appearanceConfiguration != oldValue { draw() } } }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { draw() } } }
    /// いまの内容を、色を決め直して描く。
    private var draw: () -> Void = {}
    private let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    private let waiting = NSImageView()
    let badge = NSTextField(labelWithString: "")
    /// AIが動いている間、待ち状態の記号の代わりに出す。
    let progress = NSProgressIndicator()

    init() {
        super.init(frame: .zero)
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        badge.font = .systemFont(ofSize: NSFont.labelFontSize)
        badge.lineBreakMode = .byTruncatingTail
        badge.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // プラグインの文字は、題名の真下に置く。
        let text = NSStackView(views: [label, badge])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        text.setHuggingPriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, text, waiting, progress])
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // textFieldとimageViewには接続しない。接続すると、サイドバー用の自動書式が
        // フォントと色を上書きし、待ち状態の斜体と太字が消える。
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            progress.widthAnchor.constraint(equalToConstant: 14),
            progress.heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    func show(_ content: OutlineRow.Content, model: AppModel, drafts: [String: ChatController.DraftState], working: Set<String>, badges: [String: String] = [:]) {
        draw = { [weak self, weak model] in
            guard let self, let model else { return }
            update(content, model, drafts, working)
            let text: String? = if case .task(let item) = content { badges[item.id] } else { nil }
            badge.stringValue = text ?? ""
            badge.isHidden = text == nil
            badge.textColor = secondaryTextColor
        }
        draw()
    }

    private func update(_ content: OutlineRow.Content, _ model: AppModel, _ drafts: [String: ChatController.DraftState], _ working: Set<String>) {
        let size = NSFont.systemFontSize
        var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .foregroundColor: textColor]
        var text = ""
        var description: String?
        icon.isHidden = true
        waiting.isHidden = true
        waiting.toolTip = nil
        toolTip = nil

        func show(_ item: TaskItem) {
            text = item.title
            toolTip = item.title
            let type = model.typeDefinition(item.type)
            icon.isHidden = false
            icon.image = NSImage(systemSymbolName: item.isDone ? "checkmark.circle.fill" : type.icon, accessibilityDescription: type.name)
                ?? NSImage(systemSymbolName: "circle", accessibilityDescription: type.name)
            tint(icon, secondaryTextColor)
            if item.isDone { attributes[.foregroundColor] = secondaryTextColor }
            if let state = item.waiting {
                waiting.isHidden = false
                waiting.image = state.image
                tint(waiting, state == .owner ? attentionColor : secondaryTextColor)
                waiting.toolTip = state.label
                description = "\(item.title)、\(state.label)"
                if state == .owner {
                    attributes[.font] = NSFont.boldSystemFont(ofSize: size)
                } else {
                    // 日本語のフォントには斜体がないので、文字を傾けて表す。
                    attributes[.obliqueness] = 0.2
                }
            }
        }

        switch content {
        case .group(let group, let date):
            text = group.name + (date.map { " (\($0.month)/\($0.day))" } ?? "")
            attributes[.font] = NSFont.systemFont(ofSize: size, weight: .semibold)
            attributes[.foregroundColor] = secondaryTextColor
        case .day(let date):
            text = date.description
            attributes[.foregroundColor] = secondaryTextColor
        case .trash:
            text = "ゴミ箱"
            attributes[.font] = NSFont.systemFont(ofSize: size, weight: .semibold)
            attributes[.foregroundColor] = secondaryTextColor
        // ゴミ箱のタスクも、ほかのタスクと同じ見た目にする。
        case .task(let item): show(item)
        case .trashed(let task): show(task.item)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        attributes[.paragraphStyle] = paragraph
        // 作成の状態は、待ち状態より先に知りたいので、同じ場所に出す。
        if case .task(let item) = content, let draft = drafts[item.id] {
            let (symbol, text) = draft == .running ? ("pencil.line", "AIが作成中") : ("exclamationmark.triangle.fill", "AIによる作成に失敗")
            waiting.isHidden = false
            waiting.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)
            tint(waiting, draft == .running ? secondaryTextColor : attentionColor)
            waiting.toolTip = text
            description = "\(item.title)、\(text)"
        }
        // 手で付けただけのAI待ちと、ほかのMacで動くAIは、動いていることを確かめられないので、記号のままにする。
        let isBusy = if case .task(let item) = content {
            drafts[item.id].map { $0 == .running } ?? item.waiting.showsProgress(isWorking: working.contains(item.id))
        } else { false }
        progress.isHidden = !isBusy
        if isBusy {
            waiting.isHidden = true
            progress.toolTip = waiting.toolTip ?? "AI待ち"
            progress.startAnimation(nil)
        } else {
            progress.stopAnimation(nil)
        }
        label.attributedStringValue = NSAttributedString(string: text, attributes: attributes)
        label.setAccessibilityLabel(description)
    }
}
