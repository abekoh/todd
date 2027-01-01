import CryptoKit
import Foundation

/// Herdr.appの画面に、TODDのmodを入れる。
///
/// 標準のサイドバーは書き換えても起動のたびに戻されるので、複製に差分を当て、それを使うレイアウトも複製して切り替える。
/// Herdrの更新で差分が当たらなくなったら、何も変えずに知らせる。
struct HerdrMods {
    /// 複製したレイアウトの名前
    static let layout = "todd"
    private static let sidebar = "sheet-side"
    private static let side = "todd-side", card = "todd-card"
    /// 登録の記録。これのあるmodだけを、TODDのものとして書き換える。
    private static let recordName = "todd.json"

    let environment: [String: String]
    /// アプリに同梱したmodのフォルダ
    let resources: URL?

    /// Herdr.appの設定のフォルダ
    var home: String {
        if let path = environment["HERDR_APP_HOME"], !path.isEmpty { return path }
        return "\(environment["HOME"] ?? NSHomeDirectory())/.config/herdr-app"
    }

    private var mods: URL { URL(filePath: home).appending(path: "mods", directoryHint: .isDirectory) }
    private func layoutFile(_ name: String) -> URL { URL(filePath: home).appending(path: "layouts/\(name).json") }

    // MARK: 状態

    private struct Record: Codable, Equatable {
        /// 複製したもとのレイアウト
        let layout: String
        /// もとのレイアウトの内容を表す値。Herdrの更新で変わったことを見分ける。
        let source: String
        /// 書き込んだレイアウトの内容を表す値。オーナーが手を入れたことを見分ける。
        let written: String
    }

    private enum Owner { case none, todd, other }

    private func record(of mod: String) -> Record? {
        FileManager.default.contents(atPath: mods.appending(path: "\(mod)/\(Self.recordName)").path)
            .flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    private var record: Record? { record(of: Self.side) ?? record(of: Self.card) }

    private func owner(of mod: String) -> Owner {
        Self.exists(mods.appending(path: mod)) ? record(of: mod) == nil ? .other : .todd : .none
    }

    private var layoutOwner: Owner {
        let file = layoutFile(Self.layout)
        guard Self.exists(file) else { return .none }
        let usesCard = (try? String(contentsOf: file, encoding: .utf8))?.contains("\"\(Self.card)\"") == true
        return usesCard ? .todd : .other
    }

    /// 切れたリンクも、あるものとして扱う。
    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    func state() -> Integrations.State {
        guard FileManager.default.fileExists(atPath: mods.path) else { return .blocked("Herdr.appの設定がありません。Herdr.appを一度開いてください") }
        for mod in [Self.side, Self.card] where owner(of: mod) == .other { return .blocked("同じ名前の別のmodがあります: \(mod)") }
        if layoutOwner == .other { return .blocked("同じ名前の別のレイアウトがあります: \(Self.layout)") }
        let owners = [owner(of: Self.side), owner(of: Self.card), layoutOwner]
        if owners.allSatisfy({ $0 == .none }) { return .missing }
        guard owners.allSatisfy({ $0 == .todd }), let record else { return .outdated("一部だけが登録されています") }
        do {
            let build = try build(from: record.layout)
            let isCurrent = build.source == record.source && build.mods.allSatisfy { mod, files in
                files.allSatisfy { FileManager.default.contents(atPath: mods.appending(path: "\(mod)/\($0)").path) == $1 }
            }
            return isCurrent ? .registered : .outdated("Herdr.appかTODDの更新で、登録が古くなっています")
        } catch {
            return .outdated((error as? ToddError)?.message ?? error.localizedDescription)
        }
    }

    // MARK: 組み立て

    private struct Patch: Decodable { let file: String, find: String, replace: String }

    /// 書き込む内容。modの名前ごとに、ファイルの名前と中身を持つ。
    private struct Build {
        var mods: [String: [String: Data]]
        let layout: OrderedJSON
        let source: String
    }

    private func build(from name: String) throws -> Build {
        guard let resources, let patches = FileManager.default.contents(atPath: resources.appending(path: "side/patches.json").path) else {
            throw ToddError(.notFound, "アプリの中にHerdrのmodが見つかりません")
        }
        let original = mods.appending(path: Self.sidebar, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: original.path) else { throw ToddError(.notFound, "標準のサイドバー(\(Self.sidebar))が見つかりません") }
        var side = try Self.files(in: original)
        // 自分の画像と、自分で開くメニューを、複製のものに向ける。
        for (file, data) in side where file.hasSuffix(".js") {
            side[file] = Data(String(decoding: data, as: UTF8.self)
                .replacing("mods/\(Self.sidebar)/", with: "mods/\(Self.side)/")
                .replacing("mod: \"\(Self.sidebar)\"", with: "mod: \"\(Self.side)\"").utf8)
        }
        for patch in try JSONDecoder().decode([Patch].self, from: patches) {
            let parts = side[patch.file].map { String(decoding: $0, as: UTF8.self).components(separatedBy: patch.find) } ?? []
            guard parts.count == 2 else {
                throw ToddError(.failed, "標準のサイドバーが変わったため、TODDの差分を当てられません(\(patch.file))。TODDの更新が必要です")
            }
            side[patch.file] = Data(parts.joined(separator: patch.replace).utf8)
        }
        let shared = try Self.files(in: resources)
        func adding(_ folder: String) throws -> [String: Data] {
            try Self.files(in: resources.appending(path: folder)).filter { $0.key != "patches.json" }.merging(shared) { own, _ in own }
        }
        for (file, data) in try adding("side") {
            guard side[file] == nil else { throw ToddError(.failed, "標準のサイドバーに、TODDと同じ名前のファイルがあります: \(file)") }
            side[file] = data
        }
        let (layout, source) = try patchedLayout(name)
        return Build(mods: [Self.side: side, Self.card: try adding("card")], layout: layout, source: source)
    }

    /// フォルダの直下のファイル。Herdrが置く型の定義などは、複製にも置かれるので除く。
    private static func files(in folder: URL) throws -> [String: Data] {
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
        var result: [String: Data] = [:]
        for url in urls where !url.lastPathComponent.hasSuffix(".d.ts") && url.lastPathComponent != "jsconfig.json" {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            result[url.lastPathComponent] = try Data(contentsOf: url)
        }
        return result
    }

    private func patchedLayout(_ name: String) throws -> (layout: OrderedJSON, source: String) {
        guard let data = FileManager.default.contents(atPath: layoutFile(name).path), var root = try? OrderedJSON(data), root.members != nil else {
            throw ToddError(.failed, "もとのレイアウトを読み取れません: \(name)")
        }
        guard Self.replaceSidebar(in: &root) else {
            throw ToddError(.failed, "レイアウト「\(name)」は標準のサイドバーを使っていないため、登録できません。Herdr.appで「Herdr」のレイアウトに切り替えてください")
        }
        let card = OrderedJSON.object([
            .init("id", .string(Self.card)), .init("content", .object([.init("mod", .string(Self.card))])),
            .init("edge", .string("right")), .init("align", .string("end")),
        ])
        if !Self.float(card, in: &root) { Self.append(card, to: &root) }
        root["title"] = .string("TODD")
        return (root, Self.digest(data))
    }

    private static func replaceSidebar(in node: inout OrderedJSON) -> Bool {
        var isFound = false
        if var content = node["content"], content["mod"]?.text == sidebar {
            content["mod"] = .string(side)
            node["content"] = content
            isFound = true
        }
        edit(&node) { if replaceSidebar(in: &$0) { isFound = true } }
        return isFound
    }

    /// 端末を表示する場所の右下に置く。その場所がなければ `false`
    private static func float(_ card: OrderedJSON, in node: inout OrderedJSON) -> Bool {
        if node["content"]?["tab"] != nil {
            append(card, to: &node)
            return true
        }
        var isPlaced = false
        edit(&node) { if !isPlaced { isPlaced = float(card, in: &$0) } }
        return isPlaced
    }

    private static func append(_ card: OrderedJSON, to node: inout OrderedJSON) { node["floating"] = .array((node["floating"]?.elements ?? []) + [card]) }

    private static func edit(_ node: inout OrderedJSON, _ change: (inout OrderedJSON) -> Void) {
        guard var children = node["children"]?.elements else { return }
        for index in children.indices { change(&children[index]) }
        node["children"] = .array(children)
    }

    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: 登録

    func register() throws {
        if case .blocked(let reason) = state() { throw ToddError(.failed, reason) }
        guard let status = try status() else { throw ToddError(.failed, "Herdr.appが動いていません。開いてから、もう一度登録してください") }
        // 登録し直すときは、初めに選んだレイアウトから作り直す。
        let known = record?.layout ?? (status.layout == Self.layout ? "main" : status.layout)
        let name = FileManager.default.fileExists(atPath: layoutFile(known).path) ? known : "main"
        var build = try build(from: name)
        // サイドバーの幅などの選択を、Herdrがもとのレイアウトから引き継ぐ。版がないと、Herdrはレイアウトを読まない。
        var root = build.layout
        let version = String(decoding: try run("--version").output, as: UTF8.self).split(whereSeparator: \.isWhitespace).last.map(String.init)
        root["cloned_from"] = .object([.init("name", .string(name)), .init("version", .string(version ?? "unknown"))])
        let layout = Data((root.formatted() + "\n").utf8)
        let record = Record(layout: name, source: build.source, written: Self.digest(layout))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for mod in build.mods.keys { build.mods[mod]?[Self.recordName] = try encoder.encode(record) }

        let manager = FileManager.default
        let work = URL.temporaryDirectory.appending(path: "todd-herdr-\(UUIDv7.generate())", directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: work) }
        let staged = work.appending(path: "new", directoryHint: .isDirectory), backup = work.appending(path: "old", directoryHint: .isDirectory)
        try manager.createDirectory(at: backup, withIntermediateDirectories: true)
        for (mod, files) in build.mods {
            let folder = staged.appending(path: mod, directoryHint: .isDirectory)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for (file, data) in files { try data.write(to: folder.appending(path: file)) }
            let result = try run("check", folder.path)
            guard result.status == 0 else { throw ToddError(.failed, "Herdr.appの検査を通らないため、登録しません: \(Self.message(result))") }
        }

        let file = layoutFile(Self.layout), old = manager.contents(atPath: file.path)
        try setAsideEditedLayout()
        do {
            for mod in build.mods.keys.sorted() {
                let target = mods.appending(path: mod)
                if Self.exists(target) { try manager.moveItem(at: target, to: backup.appending(path: mod)) }
                try manager.moveItem(at: staged.appending(path: mod), to: target)
            }
            // 幅などの選択も写すために、Herdrに複製させる。前の登録の選択が残っていると断られるが、そのときは残りを使う。
            if old == nil { _ = try run("do", "layout.clone", #"{"name":"\#(name)","as":"\#(Self.layout)"}"#) }
            try layout.write(to: file, options: .atomic)
            try show(Self.layout)
        } catch {
            for mod in build.mods.keys {
                let target = mods.appending(path: mod), saved = backup.appending(path: mod)
                if Self.exists(saved) || !Self.exists(staged.appending(path: mod)) { try? manager.removeItem(at: target) }
                if Self.exists(saved) { try? manager.moveItem(at: saved, to: target) }
            }
            if let old { try? old.write(to: file, options: .atomic) } else { try? manager.removeItem(at: file) }
            _ = try? run("do", "layout.switch", #"{"name":"\#(status.layout)"}"#)
            throw error
        }
    }

    func unregister() throws {
        if case .blocked(let reason) = state() { throw ToddError(.failed, reason) }
        // Herdr.appが動いていなければ、次に開いたときに、Herdrが標準のレイアウトに戻す。
        if let status = try? status(), status.layout == Self.layout {
            let name = record.map(\.layout).flatMap { FileManager.default.fileExists(atPath: layoutFile($0).path) ? $0 : nil } ?? "main"
            _ = try run("do", "layout.switch", #"{"name":"\#(name)"}"#)
        }
        try setAsideEditedLayout()
        for url in [layoutFile(Self.layout), mods.appending(path: Self.side), mods.appending(path: Self.card)] where Self.exists(url) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// オーナーが手を入れたレイアウトは、Herdrと同じ名前の付け方で残す。
    private func setAsideEditedLayout() throws {
        let file = layoutFile(Self.layout)
        guard let record, let data = FileManager.default.contents(atPath: file.path), Self.digest(data) != record.written else { return }
        try data.write(to: URL(filePath: "\(file.path).old-\(Int(Date.now.timeIntervalSince1970))"))
    }

    // MARK: Herdr.app

    private struct Status: Decodable { let layout: String, errors: [String]? }

    private func run(_ arguments: String...) throws -> Command.Result {
        guard let path = AgentEnvironment.locate("herdr-app", in: environment) else { throw ToddError(.notFound, "herdr-app コマンドが見つかりません") }
        return try Command.run(path, arguments, environment: environment, timeout: 30)
    }

    /// 動いていなければ `nil`
    private func status() throws -> Status? {
        let result = try run("status")
        guard result.status == 0 else { return nil }
        return try JSONDecoder().decode(Status.self, from: result.output)
    }

    /// レイアウトを切り替え、読み込みの失敗がないことを確かめる。
    private func show(_ name: String) throws {
        let result = try run("do", "layout.switch", #"{"name":"\#(name)"}"#)
        guard result.status == 0 else { throw ToddError(.failed, "Herdr.appのレイアウトを切り替えられません: \(Self.message(result))") }
        // ファイルの変更は、Herdrが1秒以内に読み込む。
        Thread.sleep(forTimeInterval: 1.5)
        let status = try status()
        guard status?.layout == name else { throw ToddError(.failed, "Herdr.appのレイアウトが切り替わりません") }
        if let error = status?.errors?.first(where: { $0.contains("layouts/\(name).json") || $0.contains(Self.side) || $0.contains(Self.card) }) {
            throw ToddError(.failed, "Herdr.appが読み込めないため、元に戻しました: \(error.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private static func message(_ result: Command.Result) -> String {
        String(decoding: (result.error.isEmpty ? result.output : result.error).suffix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension OrderedJSON.Member {
    fileprivate init(_ key: String, _ value: OrderedJSON) { self.init(key: key, rawKey: "\"\(key)\"", value: value) }
}
