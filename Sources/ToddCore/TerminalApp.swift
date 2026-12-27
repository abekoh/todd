import Foundation

/// herdrの画面を表示しているターミナルアプリ。
enum TerminalApp {
    /// 動いているherdrの親をたどり、アプリの場所を返す。どのターミナルを使うかを、設定しなくても分かる。
    static func showingHerdr() -> String? {
        guard let output = try? run("/bin/ps", ["-axo", "pid=,ppid=,comm="]) else { return nil }
        return application(in: output)
    }

    static func application(in processes: String) -> String? {
        var parents: [Int: (parent: Int, command: String)] = [:]
        for line in processes.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int(fields[0]), let parent = Int(fields[1]) else { continue }
            parents[pid] = (parent, fields[2].trimmingCharacters(in: .whitespaces))
        }
        for pid in parents.keys.sorted() where (parents[pid]!.command as NSString).lastPathComponent == "herdr" {
            var current = parents[pid]!.parent
            for _ in 0..<20 {
                guard let process = parents[current] else { break }
                if let range = process.command.range(of: ".app/Contents/MacOS/") {
                    return process.command[..<range.lowerBound] + ".app"
                }
                current = process.parent
            }
        }
        return nil
    }

    static func activate(_ application: String) throws { _ = try run("/usr/bin/open", ["-a", application]) }

    private static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ToddError(.failed, "\(executable) が失敗しました") }
        return String(decoding: data, as: UTF8.self)
    }
}
