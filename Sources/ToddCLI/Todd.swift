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
            Daily.self, GrillCommand.self, DraftCommand.self, ChatCommand.self, HookCommand.self, Instructions.self,
            TimelineCommand.self, PluginCommand.self, WorkspaceCommand.self, CompletionCommand.self, RepositoryCommand.self, Refresh.self, Sync.self, Config.self, Doctor.self,
        ]
    )
}

@main
enum Main {
    static func main() {
        do {
            var command = try Todd.parseAsRoot()
            try restrict(command)
            try command.run()
            if !(command is PluginCommand.Deliver) { EventDelivery.startIfNeeded() }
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

    /// 作成、作業、場所の特定のAIは、第三者が書いた文も読みながら、オーナーの見ていないところで進む。
    /// AIの種類や許可の設定に関係なく、対象のタスクを読み書きするコマンドだけを受け付ける。
    private static func restrict(_ command: any ParsableCommand) throws {
        guard let id = ProcessInfo.processInfo.environment["TODD_TAB_ID"] else { return }
        // チャットのAIは `todd` を確認なしで実行できるので、手元のファイルを、AIが読める場所へコピーする手段にさせない。
        if command is TaskCommand.Attach || command is Daily.Attach {
            throw ToddError(.invalidInput, "AIのタブからは添付できません。TODDの画面か、ターミナルで添付するように、オーナーに頼んでください")
        }
        // 確認と完了の判断はオーナーがする。
        if command is TaskCommand.Deliverable.Confirm || command is CompletionCommand.Open {
            throw ToddError(.invalidInput, "成果物の確認と、完了の画面を開く操作は、オーナーだけができます")
        }
        let tab = try ChatStore(paths: ToddPaths.resolve()).tab(id)
        // 記録のないタブは、すでに閉じられたものとして、狭い方の制限をかける。
        if let tab, [.resident, .grill, .manual].contains(tab.kind), !tab.isLocating { return }
        // 使い方の表示は、ライブラリの型になる。
        if String(reflecting: type(of: command)).hasPrefix("ArgumentParser.") { return }
        var allowed: [any ParsableCommand.Type] = [
            Current.self, TaskCommand.List.self, TaskCommand.Show.self, TypeCommand.List.self, TimelineCommand.Show.self, HookCommand.self, Instructions.self,
        ]
        if let tab, !tab.isLocating { allowed += [TaskCommand.Section.self, TaskCommand.Log.self] }
        if tab?.kind == .work { allowed += [TaskCommand.Link.self, TaskCommand.Note.List.self, TaskCommand.Note.Set.self, TaskCommand.GitHub.Add.self, TaskCommand.Deliverable.List.self, TaskCommand.Deliverable.Add.self, WorkspaceCommand.Finish.self, PluginCommand.Check.self, PluginCommand.Actions.self, PluginCommand.Run.self, PluginCommand.View.self] }
        // プラグインのボタンから始めたチャットは、対象のタスクの読み書きと、プラグインの実行を受け持つ。実行の範囲は許可の設定で絞る。
        if tab?.kind == .plugin { allowed += [TaskCommand.Edit.self, TaskCommand.Link.self, TaskCommand.Note.List.self, TaskCommand.Note.Set.self, PluginCommand.Actions.self, PluginCommand.Run.self, PluginCommand.View.self] }
        if tab?.isLocating == true { allowed += [WorkspaceCommand.Set.self, RepositoryCommand.List.self, GrillCommand.Finish.self] }
        if tab?.kind == .draft { allowed += [TaskCommand.Edit.self, TaskCommand.Link.self, WorkspaceCommand.Set.self, RepositoryCommand.List.self, DraftCommand.Finish.self] }
        guard allowed.contains(where: { $0 == type(of: command) }) else {
            throw ToddError(.invalidInput, "このタブのAIは、このコマンドを使えません")
        }
        // 完了の操作はオーナーの判断を表し、Daily Noteのボタンは対象のタスクの外を読むので、プラグインのチャットからは実行させない。
        if tab?.kind == .plugin, let run = command as? PluginCommand.Run, run.completion || run.task == nil {
            throw ToddError(.invalidInput, "このタブのAIが実行できるのは、--task を指定したボタンだけです")
        }
        // 書き込めるのは、このタブのタスクだけにする。
        let target = (command as? TaskCommand.Section)?.task ?? (command as? TaskCommand.Edit)?.task ?? (command as? WorkspaceCommand.Set)?.task
            ?? (command as? TaskCommand.Log)?.task ?? (command as? TaskCommand.Note.Set)?.task ?? (command as? TaskCommand.GitHub.Add)?.task
            ?? (command as? TaskCommand.Link)?.task ?? (command as? TaskCommand.Deliverable.Add)?.task ?? (command as? WorkspaceCommand.Finish)?.task
        // プラグインのチャットは、実行と表示の取得もタスクに書くので、対象を限る。ほかのAIは、自分の許可の設定に従う。
        let executed = tab?.kind == .plugin ? (command as? PluginCommand.Run)?.task ?? (command as? PluginCommand.View)?.task : nil
        for target in [target, executed].compactMap(\.self) where try Context().id(target) != tab?.task {
            throw ToddError(.invalidInput, "このタブの対象ではないタスクです: \(target)")
        }
        // オーナーのNoteは、オーナーと話しているAIだけが書き換えられる。
        if (command as? TaskCommand.Note.Set)?.owner == true { throw ToddError(.invalidInput, "このタブのAIは、オーナーのNoteを書き換えられません") }
        if (command as? TaskCommand.Edit)?.bodyFile != nil {
            throw ToddError(.invalidInput, "このタブのAIは、本文の全体を書き換えられません。todd task section を使ってください")
        }
        // 同じタスクで動くほかのAIが書いた内容を、消さないようにする。
        guard let tab, tab.kind == .work, let own = tab.repository, let task = tab.task,
              case let repositories = try Context().store.snapshot()[task]?.workspaces.repositories ?? [], repositories.count > 1 else { return }
        if let command = command as? TaskCommand.Section, command.section != .status || command.repository != own {
            throw ToddError(.invalidInput, "リポジトリが複数あるタスクで書ける固定項目は、Statusの自分の行(--repository \(own))だけです")
        }
        let plan = TaskWorkspace.planTitle(for: own, among: repositories)
        if let command = command as? TaskCommand.Note.Set, command.title != plan {
            throw ToddError(.invalidInput, "リポジトリが複数あるタスクで書けるNoteは「\(plan)」だけです")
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
