import ArgumentParser
import Foundation
import ToddCore

struct OutputOptions: ParsableArguments {
    @Flag(help: "JSONで出力する")
    var json = false

    func write(_ value: some Encodable, text: @autoclosure () -> String) throws {
        if json {
            print(try JSON.string(value))
        } else {
            let text = text()
            if !text.isEmpty { print(text) }
        }
    }
}

enum JSON {
    static func string(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: .current)))
        }
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}

enum Output {
    static func standardError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

/// CLIの出力に使うタスク。`group` は表示上のグループを表す。
struct TaskOutput: Encodable {
    let id: String
    let title: String
    let type: String
    let done: Bool
    let group: String
    let groupName: String
    let parent: String?
    let scheduledOn: LocalDate?
    let waiting: WaitingState?
    let workspaces: [TaskWorkspace]
    let github: [String]
    let outputs: [WorkOutput]
    let registeredAt: Date
    let doneAt: Date?
    let doneOn: LocalDate?
    let path: String

    init(_ item: TaskItem, _ snapshot: TaskSnapshot, _ store: TaskStore) {
        let group = snapshot.group(of: item)
        id = item.id
        title = item.title
        type = item.type
        done = item.isDone
        self.group = group.identifier
        groupName = snapshot.configuration.groups.first { $0.id == group }?.name ?? group.identifier
        parent = item.parent
        scheduledOn = item.scheduledOn
        waiting = item.waiting
        workspaces = item.workspaces
        github = item.github
        outputs = item.outputs
        registeredAt = item.registeredAt
        doneAt = item.doneAt
        doneOn = snapshot.doneOn(item)
        path = store.paths.taskFile(item.id).path
    }
}

extension TaskItem {
    var line: String {
        let mark = isDone ? "✓ " : ""
        let state = waiting.map { " [\($0.label)]" } ?? ""
        return "\(id.suffix(8))  \(mark)\(title)\(state)"
    }
}

extension TaskWorkspace {
    var line: String { [repository, branch.map { "(\($0))" }, worktree ?? folder].compactMap { $0 }.joined(separator: " ") }
}

extension WaitingState {
    var label: String {
        switch self {
        case .ai: "AI待ち"
        case .others: "他人待ち"
        case .owner: "オーナー待ち"
        }
    }
}

struct Context {
    let store: TaskStore

    init() throws {
        store = try TaskStore(paths: try ToddPaths.resolve())
    }

    var repositories: GhqRepositories { GhqRepositories(paths: store.paths, environment: ProcessInfo.processInfo.environment) }

    func resolve(_ reference: String, _ snapshot: TaskSnapshot) throws -> TaskItem {
        guard reference == "current" else { return try snapshot.resolve(reference) }
        guard let id = try store.selectedTask() else { throw ToddError(.notFound, "選択中のタスクがありません") }
        guard let item = snapshot[id] else { throw ToddError(.notFound, "選択中のタスクが見つかりません: \(id)") }
        return item
    }

    func id(_ reference: String) throws -> String {
        try resolve(reference, try store.snapshot()).id
    }

    func group(_ name: String, _ snapshot: TaskSnapshot) throws -> GroupID {
        guard let group = snapshot.configuration.group(named: name) else {
            let names = snapshot.configuration.groups.map(\.name).joined(separator: "、")
            throw ToddError(.notFound, "グループが見つかりません: \(name)(\(names))")
        }
        return group.id
    }

    func write(_ item: TaskItem, _ output: OutputOptions) throws {
        try output.write(TaskOutput(item, try store.snapshot(), store), text: item.line)
    }

    func warnIfUnknown(type: String?, _ snapshot: TaskSnapshot) {
        guard let type, !snapshot.configuration.types.contains(where: { $0.id == type }) else { return }
        let known = snapshot.configuration.types.map(\.id).joined(separator: "、")
        Output.standardError("警告: 定義のない種類です: \(type)(定義済み: \(known))")
    }
}

/// `-` なら標準入力、それ以外はファイルから読む。
/// チャットのAIは `todd` を確認なしで実行できるので、ほかのファイルを読む手段にならないように標準入力に限る。
func readInput(_ path: String) throws -> String {
    if path != "-", ProcessInfo.processInfo.environment["TODD_TAB_ID"] != nil {
        throw ToddError(.invalidInput, "チャットからは、ファイルではなく標準入力(-)で渡してください")
    }
    let data: Data
    if path == "-" {
        data = try FileHandle.standardInput.readToEnd() ?? Data()
    } else {
        do {
            data = try Data(contentsOf: URL(filePath: (path as NSString).expandingTildeInPath))
        } catch {
            throw ToddError(.notFound, "ファイルを読み取れません: \(path)")
        }
    }
    guard let text = String(data: data, encoding: .utf8) else {
        throw ToddError(.invalidInput, "UTF-8として読み取れません: \(path)")
    }
    return text.replacing("\r\n", with: "\n")
}

/// 本文の全体を読む。見出しが決めた形でなければ断り、長すぎる項目は知らせるだけにする。
func readBody(_ path: String) throws -> TaskBody {
    let body = TaskBody(try readInput(path))
    try body.validateFormat()
    warn(body.lengthWarnings())
    return body
}

func warn(_ messages: [String]) {
    for message in messages { Output.standardError("警告: \(message)") }
}

extension LocalDate: ExpressibleByArgument {
    public init?(argument: String) { self.init(argument) }
}

extension FixedSection: ExpressibleByArgument {}
