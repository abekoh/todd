import Foundation

struct Failure: Error { let message: String }

/// TODDからの要求。使う項目は `method` によって違う。
struct Request: Decodable {
    struct Group: Decodable {
        struct Parent: Decodable { let name: String, folder: String }
        let id: String, name: String, parent: Parent?
    }
    struct Placement: Decodable { let tab: String, group: Group?, title: String }
    struct Start: Decodable {
        let tab: String, group: Group?, name: String, command: [String], folder: String
        let environment: [String: String], unsetEnvironment: [String], size: HerdrCore.Size
    }

    let method: String
    let tab: String?
    /// タブのない端末を開くときのID
    let terminal: String?
    let group: Group?
    let start: Start?
    let tabs: [Placement]?
    /// AIに送る文
    let text: String?
}

struct Response: Encodable {
    struct Terminal: Encodable, Equatable {
        let id: String, tab: String, isLive: Bool, exitCode: Int?, wasKilled: Bool, state: String?, attach: [String]
    }

    var terminals: [Terminal]?
    var terminal: Terminal?
    var isComplete: Bool?
    var isSent: Bool?
}

struct HcPlugin {
    /// 端末がTODDのどのタブのものかを示すラベル
    static let tabLabel = "todd.tab"
    /// Herdr.appに伝えた名前。変わったときだけ伝え直し、オーナーがHerdrで付けた名前を上書きしない。
    static let nameLabel = "todd.name"
    /// Herdr.appは、この2つのラベルのある端末を、その場所に表示する。知らないIDなら、スペースやタブを作る。
    static let spaceLabel = "herdr.space", spaceTabLabel = "herdr.tab"
    /// Herdr.appが表示した端末に付けるラベル
    static let shownLabel = "where"
    static let launcher = "/usr/bin/env"

    let environment: [String: String]
    private var core: HerdrCore { HerdrCore(environment: environment) }

    func respond(to input: Data) throws -> Data {
        let request = try JSONDecoder().decode(Request.self, from: input)
        var response = Response()
        switch (request.method, request.tab) {
        case ("list", _): response.terminals = try terminals().map(describe)
        case ("start", _):
            guard let start = request.start else { throw Failure(message: "startがありません") }
            response.terminal = try describe(run(start))
        case ("stop", let tab?): try stop(tab)
        case ("arrange", _): response.isComplete = try arrange(request.tabs ?? [])
        case ("send", let tab?):
            guard let text = request.text, !text.isEmpty else { throw Failure(message: "textがありません") }
            response.isSent = try send(text, to: tab)
        case ("open", let tab?): try open(tab, request.group)
        case ("open", nil):
            guard let terminal = request.terminal, try core.terminals().contains(where: { $0.address == terminal && $0.state == "live" }) else {
                throw Failure(message: "AIの端末が見つかりません")
            }
            try focus(terminal)
        default: throw Failure(message: "対応していない要求です: \(request.method)")
        }
        return try JSONEncoder().encode(response)
    }

    private func terminals() throws -> [HerdrCore.Terminal] { try core.terminals().filter { $0.labels?[Self.tabLabel] != nil } }

    private func describe(_ terminal: HerdrCore.Terminal) throws -> Response.Terminal {
        try Self.describe(terminal, hc: core.executable())
    }

    static func describe(_ terminal: HerdrCore.Terminal, hc: String) -> Response.Terminal {
        let state: String? = switch terminal.status?.state {
        case "working", "blocked", "done": terminal.status?.state
        case "error": "done"
        // 起動した直後のidleを、応答が終わったと誤らないようにする。
        case "idle": terminal.turn ?? 0 > 0 ? "done" : "idle"
        default: nil
        }
        return Response.Terminal(
            id: terminal.address, tab: terminal.labels?[tabLabel] ?? "",
            // Herdr.appに表示した端末は、AIが異常終了すると、同じ端末のままシェルに置き換わる。それはAIとみなさない。
            isLive: terminal.state == "live" && terminal.argv?.first == launcher,
            exitCode: terminal.exitCode, wasKilled: terminal.reason == "killed", state: state, attach: [hc, "attach", terminal.address]
        )
    }

    private func run(_ start: Request.Start) throws -> HerdrCore.Terminal {
        let labels = Self.labels(start.tab, start.group)
        // herdr coreは、起動元の環境変数を端末に引き継ぐ。
        let command = [Self.launcher] + start.unsetEnvironment.flatMap { ["-u", $0] } + start.command
        return try core.start(
            command, name: start.name, folder: start.folder, environment: start.environment, labels: labels, size: start.size
        )
    }

    /// 端末を止めて、一覧からも消す。
    private func stop(_ tab: String) throws {
        for terminal in try terminals() where terminal.labels?[Self.tabLabel] == tab {
            do {
                if terminal.state == "live" { try core.kill(terminal.address) }
                try core.remove(terminal.address)
            } catch {
                // GUIとCLIが同時に止めたときは、先に消えていることがある。
                if try core.terminals().contains(where: { $0.address == terminal.address }) { throw error }
            }
        }
    }

    /// 応答を終えているAIに文を送る。
    ///
    /// オーナーが書いている途中の文を待つ間に、AIが動き出し、許可を求めることがある。そこでEnterを押すと許可したことになるので、
    /// hcが打つ直前に許可待ちかどうかを確かめられるAIにだけ送る。Codexのように状態を伝えないAIには送らない。
    private func send(_ text: String, to tab: String) throws -> Bool {
        guard let terminal = try terminals().first(where: { try $0.labels?[Self.tabLabel] == tab && describe($0).isLive }) else {
            throw Failure(message: "AIの端末が見つかりません")
        }
        // Claude Codeは、応答を終えると `done` を、そのあと `idle` を伝える。
        guard let state = terminal.status?.state, ["idle", "done"].contains(state) else { return false }
        return try core.send(text, to: terminal.address, onlyIfIdle: state == "idle")
    }

    // MARK: Herdr.app

    static func place(_ tab: String, _ group: String) -> [String: String] {
        [spaceLabel: group, spaceTabLabel: "todd-\(tab)"]
    }

    /// 起動するときに付けるラベル。`group` がなければ、Herdr.appには表示させない。
    static func labels(_ tab: String, _ group: Request.Group?) -> [String: String] {
        [tabLabel: tab].merging(group.map { place(tab, $0.id) } ?? [:]) { $1 }
    }

    /// Herdr.appから外すときに消すラベル。TODDが並べたものでなければ `nil`。
    ///
    /// オーナーが自分でHerdr.appに出した端末は、名前の記録もTODDの場所のラベルもないので、外さない。
    static func obsolete(_ labels: [String: String]) -> [String: String]? {
        guard let tab = labels[tabLabel], labels[nameLabel] != nil || labels[spaceTabLabel] == "todd-\(tab)" else { return nil }
        // herdr coreでは、空の値を書くとラベルが消える。
        return [spaceLabel: "", spaceTabLabel: "", nameLabel: ""]
    }

    /// 以前の版がHerdr.appに並べた端末を、動かしたまま画面から外す。できなければ `false` を返す。
    private func hide(_ terminal: HerdrCore.Terminal) throws -> Bool {
        guard let labels = terminal.labels, let obsolete = Self.obsolete(labels) else { return true }
        if labels[Self.shownLabel] != nil, try app("terminal.park", ["terminal": terminal.address]) != 0 { return false }
        try core.label(terminal.address, obsolete)
        return true
    }

    /// Herdr.appで開けるようにし、名前を付ける。`group` のないものは、Herdr.appから外す。名前はHerdr.appが動いている間しか付けられないので、残りがあれば `false` を返す。
    private func arrange(_ placements: [Request.Placement]) throws -> Bool {
        let placements = Dictionary(placements.map { ($0.tab, $0) }) { $1 }
        var isComplete = true
        for terminal in try terminals() where try describe(terminal).isLive {
            guard let labels = terminal.labels, let placement = labels[Self.tabLabel].flatMap({ placements[$0] }) else { continue }
            guard let group = placement.group else {
                if try !hide(terminal) { isComplete = false }
                continue
            }
            // 以前の版が起動した端末。オーナーがHerdrの画面から外したものは、名前の記録があるので戻さない。
            if labels[Self.spaceLabel] == nil, labels[Self.nameLabel] == nil {
                try core.label(terminal.address, Self.place(placement.tab, group.id))
            }
            guard labels[Self.shownLabel] != nil, labels[Self.spaceLabel] == group.id else { continue }
            let name = "\(group.name) / \(placement.title)"
            guard labels[Self.nameLabel] != name else { continue }
            // 初めて並べるときだけ用意する。オーナーが閉じたリポジトリのスペースは、開き直さない。
            if labels[Self.nameLabel] == nil, let parent = group.parent, try !show(parent) { return false }
            guard try app("space.rename", ["id": group.id, "name": group.name]) == 0,
                  try app("tab.rename", ["id": "todd-\(placement.tab)", "name": placement.title]) == 0 else { return false }
            try core.label(terminal.address, [Self.nameLabel: name])
        }
        return isComplete
    }

    /// Herdr.appで端末を前面に出す。動いていなければ起動し、画面から外されていれば戻す。
    private func open(_ tab: String, _ group: Request.Group?) throws {
        guard let terminal = try terminals().first(where: { try $0.labels?[Self.tabLabel] == tab && describe($0).isLive }) else {
            throw Failure(message: "AIの端末が見つかりません")
        }
        if terminal.labels?[Self.spaceLabel] == nil, let group { try core.label(terminal.address, Self.place(tab, group.id)) }
        try focus(terminal.address, parent: group?.parent)
    }

    private func focus(_ address: String, parent: Request.Group.Parent? = nil) throws {
        guard let command = Command.locate("herdr-app", in: environment) else {
            throw Failure(message: "herdr-app コマンドが見つかりません。Herdr.app(https://herdr.dev)をインストールしてください")
        }
        // 別の設定フォルダを使う窓は、アプリの起動では開けない。
        if environment["HERDR_APP_HOME"] == nil {
            let bundle = URL(filePath: command).resolvingSymlinksInPath()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard try Command.run("/usr/bin/open", [bundle.path], environment: environment, timeout: 10).status == 0 else {
                throw Failure(message: "Herdr.appを開けません")
            }
        }
        // 窓が開き、端末が並ぶまで待つ。
        for _ in 0..<20 {
            if try app("pane.focus", ["terminal": address]) == 0 {
                // 並べ方の補助なので、できなくても失敗にしない。
                if let parent { _ = try? show(parent) }
                return
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        throw Failure(message: "Herdr.appに端末を表示できませんでした")
    }

    /// もとのリポジトリのスペースがなければ作る。Herdr.appは、それがあるときだけ、worktreeのスペースをその下に並べる。
    private func show(_ parent: Request.Group.Parent) throws -> Bool {
        struct Output: Decodable {
            struct Space: Decodable { let folder: String?, machine: String? }
            let spaces: [Space]
        }
        struct New: Encodable { let name: String, folder: String, focus = false }
        guard let app = Command.locate("herdr-app", in: environment) else { return false }
        let result = try Command.run(app, ["ls"], environment: environment, timeout: 3)
        guard result.status == 0 else { return false }
        func resolved(_ path: String) -> String { URL(filePath: path).resolvingSymlinksInPath().path }
        let folder = resolved(parent.folder)
        let spaces = try JSONDecoder().decode(Output.self, from: result.output).spaces
        if spaces.contains(where: { $0.machine == nil && $0.folder.map(resolved) == folder }) { return true }
        return try self.app("space.new", New(name: parent.name, folder: parent.folder)) == 0
    }

    private func app(_ command: String, _ arguments: some Encodable) throws -> Int32 {
        guard let app = Command.locate("herdr-app", in: environment) else { return -1 }
        // 名前が `-` で始まっても引数と解釈されないように、JSONで渡す。
        let json = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        return try Command.run(app, ["do", command, json], environment: environment, timeout: 3).status
    }
}
