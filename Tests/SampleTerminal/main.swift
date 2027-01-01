// テスト専用の端末プラグイン。hcを使わず、AIの出力をファイルに書き、tailで表示する。
// 必須の機能(list、start、stop)だけを持ち、AIの状態も伝えない。
import Foundation

struct Request: Decodable {
    struct Start: Decodable {
        let tab: String, command: [String], folder: String, environment: [String: String]
    }
    let method: String, tab: String?, start: Start?
}

struct Terminal: Codable { let id: String, tab: String, isLive: Bool, attach: [String] }
struct Response: Encodable { var terminals: [Terminal]?, terminal: Terminal? }

let state = URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent().appending(path: "state", directoryHint: .isDirectory).resolvingSymlinksInPath()
try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)

func terminals() throws -> [Terminal] {
    try FileManager.default.contentsOfDirectory(at: state, includingPropertiesForKeys: nil).filter { $0.pathExtension == "pid" }.map { file in
        let pid = try String(contentsOf: file, encoding: .utf8), name = file.deletingPathExtension()
        return Terminal(
            id: pid, tab: name.lastPathComponent, isLive: kill(pid_t(pid)!, 0) == 0,
            attach: ["/usr/bin/tail", "-n", "+1", "-f", name.appendingPathExtension("log").path]
        )
    }
}

let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readToEnd() ?? Data())
var response = Response()
switch request.method {
case "list": response.terminals = try terminals()
case "start":
    let start = request.start!, base = state.appending(path: start.tab)
    let log = base.appendingPathExtension("log").path, input = base.appendingPathExtension("in").path
    FileManager.default.createFile(atPath: log, contents: nil)
    unlink(input)
    mkfifo(input, 0o600)
    let process = Process()
    process.executableURL = URL(filePath: start.command[0])
    process.arguments = Array(start.command.dropFirst())
    process.environment = start.environment
    process.currentDirectoryURL = URL(filePath: start.folder)
    // 読み書きの両方で開き、書き手がいなくても入力が終わらないようにする。
    process.standardInput = FileHandle(fileDescriptor: open(input, O_RDWR))
    process.standardOutput = FileHandle(forWritingAtPath: log)
    process.standardError = FileHandle.nullDevice
    try process.run()
    try "\(process.processIdentifier)".write(to: base.appendingPathExtension("pid"), atomically: true, encoding: .utf8)
    response.terminal = try terminals().first { $0.tab == start.tab }
case "stop":
    for terminal in try terminals() where terminal.tab == request.tab {
        kill(pid_t(terminal.id)!, SIGKILL)
        try FileManager.default.removeItem(at: state.appending(path: "\(terminal.tab).pid"))
    }
default: exit(1)
}
FileHandle.standardOutput.write(try JSONEncoder().encode(response))
