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
            TimelineCommand.self, PluginCommand.self, WorkspaceCommand.self, Refresh.self, Config.self, Doctor.self,
        ]
    )
}

@main
enum Main {
    static func main() {
        do {
            var command = try Todd.parseAsRoot()
            try restrictDraft(command)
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

    /// 作成タブはオーナーが見ていない裏で進み、第三者が書いた項目も読む。
    /// AIの種類や許可の設定に関係なく、内容を書くためのコマンドだけを受け付ける。
    private static func restrictDraft(_ command: any ParsableCommand) throws {
        guard let tab = ProcessInfo.processInfo.environment["TODD_TAB_ID"] else { return }
        let allowed: [any ParsableCommand.Type] = [
            Current.self, TaskCommand.List.self, TaskCommand.Show.self, TaskCommand.Section.self, TaskCommand.Edit.self,
            TypeCommand.List.self, TimelineCommand.Show.self, DraftCommand.Finish.self, HookCommand.self,
        ]
        // 使い方の表示は、ライブラリの型になる。
        if allowed.contains(where: { $0 == type(of: command) }) || String(reflecting: type(of: command)).hasPrefix("ArgumentParser.") { return }
        guard try ChatStore(paths: ToddPaths.resolve()).tab(tab)?.kind == .draft else { return }
        throw ToddError(.invalidInput, "タスクの内容を書いている間は、このコマンドを使えません")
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
