import ArgumentParser
import Foundation
import ToddCore

struct Todd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "todd",
        abstract: "TODDのタスクを操作する",
        discussion: """
            タスクは、IDの全体か、一意に決まる末尾4文字以上で指定します。\
            current と書くと、TODDで選択中のタスクになります。
            """,
        subcommands: [
            Current.self, Select.self, TaskCommand.self, GroupCommand.self, TypeCommand.self,
            Daily.self, GrillCommand.self, DraftCommand.self, ChatCommand.self, HookCommand.self,
            TimelineCommand.self, PluginCommand.self, Refresh.self, Config.self, Doctor.self,
        ]
    )
}

@main
enum Main {
    static func main() {
        do {
            var command = try Todd.parseAsRoot()
            try command.run()
        } catch let error as ToddError {
            fail(error.message, code: error.code.rawValue, exitCode: error.code.exitCode)
        } catch {
            let exitCode = Todd.exitCode(for: error)
            if exitCode == .success || error is ExitCode {
                Todd.exit(withError: error)
            }
            if exitCode == .validationFailure {
                fail(Todd.fullMessage(for: error), code: ToddError.Code.invalidInput.rawValue, exitCode: 2, prefix: "")
            }
            fail("\(error)", code: ToddError.Code.failed.rawValue, exitCode: 1)
        }
    }

    private static func fail(_ message: String, code: String, exitCode: Int32, prefix: String = "エラー: ") -> Never {
        struct Failure: Encodable {
            struct Detail: Encodable { let code: String, message: String }
            let error: Detail
        }
        if CommandLine.arguments.contains("--json"), let json = try? JSON.string(Failure(error: .init(code: code, message: message))) {
            Output.standardError(json)
        } else {
            Output.standardError(prefix + message)
        }
        exit(exitCode)
    }
}

extension ToddError.Code {
    var exitCode: Int32 {
        switch self {
        case .failed: 1
        case .invalidInput: 2
        case .notFound: 3
        case .confirmationRequired: 4
        }
    }
}
