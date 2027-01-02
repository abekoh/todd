import AppKit
import SwiftUI
import ToddCore

public struct SettingsView: View {
    let model: AppModel
    @Environment(\.controlActiveState) private var activeState

    public init(model: AppModel) { self.model = model }

    public var body: some View {
        TabView {
            Tab("一般", systemImage: "gearshape") { GeneralSettings(model: model) }
            Tab("外観", systemImage: "paintpalette") { AppearanceSettings(model: model) }
            Tab("グループ", systemImage: "folder") { GroupSettings(model: model) }
            Tab("種類", systemImage: "tag") { TypeSettings(model: model) }
            Tab("リポジトリ", systemImage: "externaldrive") { RepositorySettings(model: model) }
            Tab("プラグイン", systemImage: "puzzlepiece.extension") { PluginSettings(model: model) }
            Tab("連携", systemImage: "link") { IntegrationSettings(model: model) }
            Tab("同期", systemImage: "arrow.triangle.2.circlepath") { SyncSettings(model: model) }
        }
        .frame(width: 580, height: 560)
        .errorAlert(model, inSettings: true)
        .terminalSwitchAlert(model.chat, inSettings: true)
        .tint(model.appearance.accentColor.map(Color.init(nsColor:)))
        .onChange(of: activeState, initial: true) { if activeState == .key { model.isSettingsActive = true } }
        .onDisappear { model.isSettingsActive = false }
    }
}

/// 説明文の書式
private struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

// MARK: 一般

private struct GeneralSettings: View {
    let model: AppModel
    @State private var commands: [AppModel.RequiredCommand] = []
    @State private var newRoot: URL?

    var body: some View {
        Form {
            Section {
                Picker("既定のAI", selection: Binding { model.agent } set: { agent in model.configure { $0.agent = agent } }) {
                    ForEach(ChatAgent.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                Picker("日付を切り替える時刻", selection: Binding { model.configuration.dayStartHour } set: { hour in
                    model.configure { $0.dayStartHour = hour }
                }) {
                    ForEach(0..<24, id: \.self) { Text("\($0):00").tag($0) }
                }
            } footer: {
                Note("次に始める会話と作業から使います。作業、Grill、作成と、「+」で追加するチャットでは、始めるときに別のAIも選べます。")
            }
            Section("データの保存先") {
                LabeledContent {
                    Button("変更…", action: choose).disabled(!model.canChangeDataRoot)
                } label: {
                    Text(LocalPath.abbreviate(model.paths.dataRoot.path)).textSelection(.enabled)
                    Text(
                        model.canChangeDataRoot
                            ? "このMacだけの設定です。DropboxやOneDriveの中にすると、ほかのMacと共有できます。"
                            : "環境変数 TODD_DATA_DIR で決めているため、ここでは変えられません。"
                    )
                }
            }
            Section("外部のコマンド") {
                ForEach(commands) { command in
                    LabeledContent {
                        if let path = command.path {
                            Text(LocalPath.abbreviate(path)).textSelection(.enabled)
                        } else {
                            Label("見つかりません", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    } label: {
                        Text(command.name)
                        Text(command.purpose)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { commands = model.requiredCommands(in: await AgentEnvironment.shared.value) }
        .alert(
            "保存先を変えて、TODDを開き直しますか?",
            isPresented: Binding { newRoot != nil } set: { if !$0 { newRoot = nil } }, presenting: newRoot
        ) { folder in
            Button("変えて開き直す") { model.changeDataRoot(to: folder) }
            Button("キャンセル", role: .cancel) {}
        } message: { folder in
            Text("\(LocalPath.abbreviate(folder.path))\n\nいまのファイルは移動しません。引き継ぐときは、先に中身をコピーしてください。")
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = model.paths.dataRoot
        panel.prompt = "選択"
        guard panel.runModal() == .OK, let url = panel.url, url.standardizedFileURL.path != model.paths.dataRoot.standardizedFileURL.path else { return }
        newRoot = url
    }
}

// MARK: 外観

private struct AppearanceSettings: View {
    let model: AppModel
    @State private var pasted = ""
    @State private var result: Result<String, ToddError>?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let appearance = model.appearance
        Form {
            Section {
                Picker("明るさ", selection: binding(\.mode)) {
                    ForEach(AppearanceConfiguration.Mode.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(appearance.palette != nil)
                if appearance.palette != nil { Note("この配色では、明るさは背景の色に合わせて決まります。") }
                LabeledContent("配色") {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(76), spacing: 8), count: 4), spacing: 10) {
                        ForEach(AppearanceConfiguration.Theme.allCases, id: \.self) { theme in
                            swatch(theme.name, isSelected: appearance.theme == theme) { sample(theme) } action: { set(\.theme, theme) }
                        }
                    }
                }
                if appearance.theme != .custom {
                    Picker("アクセントの色", selection: binding(\.accent)) {
                        ForEach(AppearanceConfiguration.Accent.allCases, id: \.self) { accent in
                            Label {
                                Text(accent == .system && appearance.palette != nil ? "配色に合わせる" : accent.name)
                            } icon: {
                                Image(nsImage: Self.dot(accent.color ?? appearance.palette?[.accent].color ?? .controlAccentColor))
                            }
                            .tag(accent)
                        }
                    }
                }
            } footer: {
                Note("Latte、Frappé、Macchiato、MochaはCatppuccinの配色です。ほかのMacとも共有します。チャットの中の文字の色は、Claude CodeやCodexの設定で決まります。")
            }
            Section("まとめて指定") {
                TextField("配色の文字列", text: $pasted, prompt: Text("#1E1E2E,#F8F8FA,#CBA6F7,…"))
                    .labelsHidden().font(.body.monospaced())
                    .onChange(of: pasted) { apply(pasted) }
                switch result {
                case .success(let message): Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                case .failure(let error): Label(error.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                case nil: Note("Slackの配色の文字列を貼り付けると、すぐに適用します。")
                }
            }
            Section {
                ForEach(ThemePalette.Role.allCases, id: \.self) { role in
                    ColorRow(name: role.name, value: visible[role]) { set(role, $0) }
                }
            } header: {
                HStack {
                    Text("1つずつ指定")
                    Spacer()
                    Button("文字列をコピー") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(visible.text, forType: .string)
                    }
                    .help("いまの6色を、「まとめて指定」に貼り付けられる形でコピーする")
                }
            } footer: {
                Note("どれかを変えると、いまの配色をもとにした「カスタム」に切り替わります。")
            }
        }
        .formStyle(.grouped)
    }

    private var visible: ThemePalette {
        model.appearance.visiblePalette(in: NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)!)
    }

    private func set(_ role: ThemePalette.Role, _ color: HexColor) {
        let visible = visible
        model.configure { configuration in
            // 続けて変えたときに前の変更を消さないように、保存されている色をもとにする。
            var palette = configuration.appearance.theme == .custom ? configuration.appearance.palette ?? visible : visible
            palette[role] = color
            configuration.appearance.use(palette)
        }
    }

    private func apply(_ text: String) {
        guard !text.allSatisfy(\.isWhitespace) else { return result = nil }
        do {
            let palette = try ThemePalette(parsing: text)
            model.configure { $0.appearance.use(palette) }
            result = .success("適用しました")
        } catch {
            result = .failure(error as? ToddError ?? ToddError(.failed, "\(error)"))
        }
    }

    private func sample(_ theme: AppearanceConfiguration.Theme) -> some View {
        var appearance = model.appearance
        (appearance.theme, appearance.accent) = (theme, .system)
        return RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: appearance.background))
            .overlay(alignment: .leading) {
                Rectangle().fill(Color(nsColor: appearance.sidebar ?? .windowBackgroundColor)).frame(width: 18)
            }
            .overlay(alignment: .trailing) {
                VStack(alignment: .leading, spacing: 4) {
                    Capsule().fill(Color(nsColor: appearance.text)).frame(width: 26, height: 3)
                    Capsule().fill(Color(nsColor: appearance.accentColor ?? .controlAccentColor)).frame(width: 18, height: 5)
                }
                .padding(.trailing, 8)
            }
            .clipShape(.rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
            .frame(width: 60, height: 38)
    }

    private func swatch(_ name: String, isSelected: Bool, @ViewBuilder sample: () -> some View, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                sample().padding(3)
                    .overlay { if isSelected { RoundedRectangle(cornerRadius: 9).strokeBorder(.tint, lineWidth: 2) } }
                Text(name).font(.caption)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// メニューの中でも色が消えないように、画像として描く。
    private static func dot(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
    }

    private func binding<Value: Sendable>(_ path: WritableKeyPath<AppearanceConfiguration, Value> & Sendable) -> Binding<Value> {
        Binding { model.appearance[keyPath: path] } set: { set(path, $0) }
    }

    private func set<Value: Sendable>(_ path: WritableKeyPath<AppearanceConfiguration, Value> & Sendable, _ value: Value) {
        model.configure { $0.appearance[keyPath: path] = value }
    }
}

/// 色の見本とカラーコードで、1つの色を変える行
private struct ColorRow: View {
    let name: String
    let value: HexColor
    let save: (HexColor) -> Void
    @State private var color = Color.clear
    @State private var text = ""
    @State private var pending: Task<Void, Never>?
    @FocusState private var isFocused: Bool

    var body: some View {
        LabeledContent(name) {
            HStack {
                TextField(name, text: $text).labelsHidden().font(.body.monospaced()).frame(width: 90)
                    .focused($isFocused)
                    .onSubmit(commit)
                    .onChange(of: isFocused) { if !isFocused { commit() } }
                ColorPicker(name, selection: $color, supportsOpacity: false).labelsHidden()
                    .onChange(of: color) { picked() }
            }
        }
        .onChange(of: value, initial: true) {
            // 色を選んでいる途中なら、保存された少し前の色に戻さない。
            guard pending == nil else { return }
            (color, text) = (Color(nsColor: value.color), value.text)
        }
    }

    /// 色を選んでいる間は何度も呼ばれるので、落ち着いてから保存する。
    private func picked() {
        let new = HexColor(NSColor(color))
        guard new != value || pending != nil else { return }
        text = new.text
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            pending = nil
            if new != value { save(new) }
        }
    }

    private func commit() {
        guard let new = HexColor(text.trimmingCharacters(in: .whitespaces)) else { return text = value.text }
        text = new.text
        if new != value { save(new) }
    }
}

// MARK: グループ

private struct GroupSettings: View {
    let model: AppModel
    @State private var request: GroupNameRequest?
    @State private var deleting: GroupDefinition?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            List {
                ForEach(model.configuration.groups, id: \.id) { group in
                    HStack {
                        Text(group.name)
                        Spacer()
                        if case .custom = group.id {
                            Button("名前を変更…") { request = GroupNameRequest(group: group) }
                            Button("削除", systemImage: "trash") { deleting = group }.labelStyle(.iconOnly).help("削除")
                        } else {
                            Text("組み込み").foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, 3)
                }
                .onMove(perform: model.moveGroups)
            }
            .listStyle(.bordered)
            HStack {
                Note("ドラッグすると、ツリーに並ぶ順を変えられます。")
                Spacer()
                Button("追加…") { request = GroupNameRequest() }
            }
        }
        .padding(20)
        .sheet(item: $request) { GroupNameSheet(model: model, request: $0) }
        .alert(
            "「\(deleting?.name ?? "")」を削除しますか?",
            isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }, presenting: deleting
        ) { group in
            Button("削除", role: .destructive) { model.deleteGroup(group.id) }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("中のタスクは、Laterに移します。")
        }
    }
}

// MARK: 種類

private struct TypeRequest: Identifiable {
    let id = UUID()
    /// 変える種類。`nil` なら新しく作る。
    var type: TypeDefinition?
}

private struct TypeSettings: View {
    let model: AppModel
    @State private var request: TypeRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            List(model.configuration.types, id: \.id) { type in
                HStack {
                    TypeIcon(name: type.icon).frame(width: 22)
                    Text(type.name)
                    Text(type.id).font(.callout.monospaced()).foregroundStyle(.secondary)
                    Spacer()
                    if model.configuration.customTypes.contains(where: { $0.id == type.id }) {
                        Button("編集…") { request = TypeRequest(type: type) }
                        Button("削除", systemImage: "trash") { model.deleteType(type.id) }.labelStyle(.iconOnly).help("削除")
                    } else {
                        Text("組み込み").foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 3)
            }
            .listStyle(.bordered)
            HStack {
                Note("種類を削除しても、その種類のタスクは残り、「その他」と同じ表示になります。")
                Spacer()
                Button("追加…") { request = TypeRequest() }
            }
        }
        .padding(20)
        .sheet(item: $request) { TypeSheet(model: model, request: $0) }
    }
}

private struct TypeIcon: View {
    let name: String
    static func exists(_ name: String) -> Bool { NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil }
    var body: some View { Image(systemName: Self.exists(name) ? name : "circle").foregroundStyle(.secondary) }
}

private struct TypeSheet: View {
    let model: AppModel
    let request: TypeRequest
    @State private var id = ""
    @State private var name = ""
    @State private var icon = "circle"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.type == nil ? "種類を追加" : "種類を編集").font(.headline)
            Form {
                TextField("名前", text: $name)
                TextField("識別子", text: $id, prompt: Text("英小文字、数字、-")).disabled(request.type != nil)
                LabeledContent("アイコン") {
                    HStack {
                        TextField("アイコン", text: $icon, prompt: Text("SF Symbolsの名前")).labelsHidden()
                        TypeIcon(name: icon)
                    }
                }
            }
            if !TypeIcon.exists(icon) { Note("SF Symbolsに、この名前の記号はありません。") }
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.type == nil ? "追加" : "変更") {
                    model.saveType(TypeDefinition(id: id, name: name, icon: icon), isNew: request.type == nil)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.allSatisfy(\.isWhitespace) || !TypeDefinition.isValid(id: id) || !TypeIcon.exists(icon))
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { if let type = request.type { (id, name, icon) = (type.id, type.name, type.icon) } }
    }
}

// MARK: リポジトリ

private struct RepositorySettings: View {
    let model: AppModel
    private var repositories: RepositoryController { model.repositories }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            List(repositories.items) { item in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(item.id).textSelection(.enabled)
                        if !item.isLocal { Text("このMacにない").font(.caption).foregroundStyle(.secondary) }
                    }
                    Text(item.entry.summary ?? "まだ要約していません").font(.callout).foregroundStyle(.secondary)
                    if !item.entry.technologies.isEmpty {
                        Text(item.entry.technologies.joined(separator: "、")).font(.caption).foregroundStyle(.secondary)
                    }
                    if let note = item.entry.note { Label(note, systemImage: "note.text").font(.callout) }
                }
                .padding(.vertical, 3)
            }
            .listStyle(.bordered)
            if let error = repositories.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack {
                if repositories.isUpdating {
                    ProgressView().controlSize(.small)
                    if let progress = repositories.progress, progress.total > 0 { Text("\(progress.done)/\(progress.total)").monospacedDigit() }
                } else if let message = repositories.message {
                    Text(message).foregroundStyle(.secondary)
                }
                Spacer()
                Button("ファイルを開く") { NSWorkspace.shared.open(repositories.file) }.disabled(!repositories.items.contains { $0.entry.summary != nil })
                Button("すべて要約し直す") { Task { await repositories.update(all: true) } }.disabled(repositories.isUpdating)
                Button("更新") { Task { await repositories.update() } }.disabled(repositories.isUpdating)
            }
            Note("ghqで管理しているリポジトリの索引です。AIが、タスクの作業場を決めるときに読みます。「更新」では、新しいものと変わったものだけを要約します。READMEや依存の定義の抜粋を、非公開のリポジトリの分もClaudeに送ります。ファイルに note を書くと、更新しても残ります。")
        }
        .padding(20)
        .task { await repositories.load() }
    }
}

// MARK: プラグイン

private struct PluginSettings: View {
    let model: AppModel
    @State private var pluginImport: AppModel.PluginImport?
    @State private var removing: Plugin?
    private var timeline: TimelineController { model.timeline }

    private static let guide = URL(string: "https://github.com/abekoh/todd/blob/main/docs/plugin-guide.md")!

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Button("フォルダから追加…") { choose() }
                } label: {
                    Text("プラグインを追加")
                    Text("このMacにだけ取り込みます。プラグインのフォルダを並べたフォルダを選ぶと、まとめて追加できます。")
                }
                Button("プラグインの作り方") { model.openLink(Self.guide) }.buttonStyle(.link)
                ForEach(timeline.catalog.problems, id: \.file) { problem in
                    Label("\(LocalPath.abbreviate(problem.file)): \(problem.message)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            Section("タイムライン") {
                Toggle("TODDの出来事を表示（すべてのMac）", isOn: Binding {
                    model.configuration.showToddEvents
                } set: { enabled in
                    model.configure { $0.showToddEvents = enabled }
                })
            }
            ForEach(timeline.catalog.timeline) { plugin in
                Section {
                    Toggle(isOn: Binding { timeline.configuration(of: plugin).enabled == true } set: { model.enable(plugin, $0) }) {
                        Label { Text(plugin.name) } icon: { PluginIcon(plugin: plugin) }
                        Text(([plugin.fetches ? "タイムラインに取り込み、内容を保存します。すべてのMacで有効になります。" : "すべてのMacで有効になります。"] + plugin.extensionSummary).joined(separator: "\n"))
                    }
                    fields(plugin)
                    if !plugin.isBundled { management(plugin) }
                }
            }
            Section("AIの端末") {
                let chat = model.chat, selected = model.configuration.terminal ?? chat.pendingTerminal?.plugin ?? chat.terminalPlugin ?? ""
                if chat.terminalPlugins.count > 1 {
                    Picker("使うツール", selection: Binding { selected } set: { if $0 != selected { chat.requestSwitch(to: $0, fromSettings: true) } }) {
                        ForEach(chat.terminalPlugins) { Text($0.name).tag($0.id) }
                        if !chat.terminalPlugins.contains(where: { $0.id == selected }) { Text("\(Plugin.visible(selected))（このMacにない）").tag(selected) }
                    }
                } else {
                    LabeledContent("使うツール", value: chat.terminalPlugins.first { $0.id == selected }?.name ?? "\(Plugin.visible(selected))（このMacにない）")
                }
                if let pending = chat.pendingTerminal {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("変わった設定は、動いているAIを止めるまで使いません", systemImage: "clock.arrow.circlepath")
                        Button("切り替える…") { chat.requestSwitch(to: pending.plugin, fromSettings: true) }
                    }
                }
                ForEach(chat.terminalPlugins.filter { $0.id == selected }) { fields($0) }
                ForEach(chat.terminalPlugins.filter { !$0.isBundled }) { plugin in
                    management(plugin, isInUse: [selected, chat.terminalPlugin].contains(plugin.id))
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $pluginImport) { PluginImportSheet(model: model, request: $0) }
        .alert(
            "\(removing?.name ?? "")を削除しますか?",
            isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } }, presenting: removing
        ) { plugin in
            Button("削除", role: .destructive) { Task { await model.removePlugin(plugin.id) } }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("このMacから削除します。取得済みの項目と設定は残ります。")
        }
    }

    /// 追加したプラグインの版と、更新、削除
    private func management(_ plugin: Plugin, isInUse: Bool = false) -> some View {
        LabeledContent {
            Button("更新…") { update(plugin) }.help("取り込んだときのフォルダから、もう一度取り込みます")
            Button("削除…", role: .destructive) { removing = plugin }
                .disabled(isInUse).help(isInUse ? "AIの端末に使用中なので、別のツールに切り替えてから削除してください" : "このMacから削除します")
        } label: {
            Text(plugin.manifest.type == .terminal ? plugin.name : "追加したプラグイン")
            Text("版 \(plugin.displayVersion)")
        }
    }

    private func update(_ plugin: Plugin) {
        Task {
            if let source = await model.pluginSource(plugin.id) {
                pluginImport = await model.findPlugins(in: source, updating: plugin.id)
            } else {
                choose(updating: plugin)
            }
        }
    }

    private func choose(updating plugin: Plugin? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "選択"
        panel.message = plugin.map { "\($0.name)を取り込んだフォルダが分かりません。新しい版のフォルダを選んでください" } ?? "プラグインのフォルダか、それを並べたフォルダを選んでください"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task { pluginImport = await model.findPlugins(in: folder, updating: plugin?.id) }
    }

    private func fields(_ plugin: Plugin) -> some View {
        let configuration = model.configuration.plugins[plugin.id] ?? PluginConfiguration()
        return ForEach(plugin.manifest.settings ?? [], id: \.key) { setting in
            PluginField(setting: setting, value: setting.text(in: configuration), isDefault: configuration.settings[setting.key] == nil) {
                model.setPlugin(plugin, setting.key, to: $0)
            }
        }
    }
}

/// 見つけたプラグインから、取り込むものを選ぶ画面
struct PluginImportSheet: View {
    let model: AppModel
    let request: AppModel.PluginImport
    @State private var excluded: Set<String> = []
    @State private var isInstalling = false
    @Environment(\.dismiss) private var dismiss

    private var chosen: [PluginInstaller.Candidate] { request.candidates.filter { $0.canInstall && !excluded.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("プラグインを取り込む").font(.headline)
            Note("プラグインは、このMacでプログラムとして動きます。中身を信頼できるものだけを選んでください。タイムラインのプラグインは、有効にするまで取得を始めません。")
            Form { ForEach(request.candidates) { row($0) } }
                .formStyle(.grouped)
                .frame(height: min(CGFloat(request.candidates.count) * 84 + 40, 340))
            HStack {
                if isInstalling { ProgressView().controlSize(.small) }
                Spacer()
                Button("キャンセル", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("取り込む", action: install).keyboardShortcut(.defaultAction).disabled(chosen.isEmpty)
            }
            .disabled(isInstalling)
        }
        .padding(20)
        .frame(width: 500)
        .interactiveDismissDisabled(isInstalling)
    }

    @ViewBuilder private func row(_ candidate: PluginInstaller.Candidate) -> some View {
        if let error = candidate.error {
            // 選べない行でも理由を読めるように、薄くしない。
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(candidate.name) \(candidate.version)")
                    Text("取り込めません: \(error)").font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        } else {
            Toggle(isOn: Binding { !excluded.contains(candidate.id) } set: { isOn in
                if isOn { excluded.remove(candidate.id) } else { excluded.insert(candidate.id) }
            }) {
                Text("\(candidate.name) \(candidate.version)")
                Text(candidate.plugin?.manifest.type == .terminal ? "AIの端末を動かす" : "タイムラインに流す")
                if !candidate.requires.isEmpty { Text("必要なコマンド: \(candidate.requires.joined(separator: "、"))") }
                if let notice = candidate.notice { Text(notice).foregroundStyle(.orange) }
            }
            .toggleStyle(.checkbox)
        }
    }

    private func install() {
        isInstalling = true
        Task {
            await model.install(chosen)
            dismiss()
        }
    }
}

/// マニフェストに書かれた型に合わせた入力欄
private struct PluginField: View {
    let setting: PluginManifest.Setting
    let value: String
    let isDefault: Bool
    /// `nil` を渡すと、既定に戻す。
    let save: (String?) -> Void
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack {
            switch setting.type {
            case .boolean:
                Toggle(setting.label, isOn: Binding { Bool(value) ?? false } set: { save(String($0)) })
            case .choice:
                Picker(setting.label, selection: Binding { value } set: { save($0) }) {
                    ForEach(setting.choices ?? [], id: \.self) { Text($0).tag($0) }
                }
            case .string, .number, .text:
                TextField(setting.label, text: $text)
                    .focused($isFocused)
                    .onSubmit(commit)
                    .onChange(of: isFocused) { if !isFocused { commit() } }
                    .onChange(of: value, initial: true) { old, new in if !isFocused || text == old { text = new } }
                    .onDisappear(perform: commit)
            }
            if !isDefault {
                Button("既定に戻す", systemImage: "arrow.uturn.backward") { save(nil) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("既定に戻す")
            }
        }
    }

    private func commit() {
        guard text != value else { return }
        if (try? setting.parse(text)) == nil { text = value } else { save(text) }
    }
}

// MARK: 同期

private struct SyncSettings: View {
    let model: AppModel
    private var sync: SyncController { model.sync }

    var body: some View {
        Form {
            Section {
                ForEach(sync.replicas) { replica in
                    LabeledContent {
                        if let error = replica.error {
                            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        } else if let date = replica.exportedAt {
                            Text(date.formatted(date: .numeric, time: .shortened))
                        }
                    } label: {
                        Text(replica.name ?? "名前の分からないMac")
                        if replica.isThisMac { Text("このMac") }
                    }
                }
                if let error = sync.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
                }
            } header: {
                HStack {
                    Text("最後に書き出した時刻")
                    Spacer()
                    if sync.isSyncing { ProgressView().controlSize(.small) }
                    Button("今すぐ同期") { Task { await sync.run() } }.disabled(sync.isSyncing)
                }
            } footer: {
                Note("タイムラインの項目とお気に入りは、データの保存先の sync フォルダを通して自動で合わせます。タスクと設定はファイルなので、保存先のクラウドストレージが同期します。チャットの記録は共有しません。")
            }
        }
        .formStyle(.grouped)
    }
}
