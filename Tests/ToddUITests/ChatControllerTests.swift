import AppKit
import Foundation
import Testing
@testable import ToddCore
@testable import ToddUI

/// AIの代わりに、受け取った引数を記録し、本物と同じように `todd` とhookを呼ぶシェルスクリプトを動かす。
@MainActor
@Suite(.serialized) struct ChatControllerTests {
    let scratch: Scratch
    let model: AppModel
    var chat: ChatController { model.chat }
    var log: URL { scratch.root.appending(path: "log") }

    init() throws {
        let scratch = try Scratch()
        self.scratch = scratch
        let bin = scratch.root.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            hook() { printf '{"hook_event_name":"%s","session_id":"s"}' "$1" | todd hook; }
            # 長い行は、同時に書くほかのAIの記録と混ざるので、指示文は記録しない。
            line=start; skip=
            for argument in "$@"; do
                if [ -n "$skip" ]; then skip=; continue; fi
                if [ "$argument" = --append-system-prompt ]; then skip=1; continue; fi
                line="$line $argument"
            done
            printf '%s\\n' "$line" >> '\(scratch.root.path)/log'
            printf '端末の表示\\n'
            case "$*" in *信頼*) read -r answer ;; esac
            hook SessionStart
            case "$*" in
            *todd-draft*失敗*) hook UserPromptSubmit; hook Stop ;;
            *todd-draft*) hook UserPromptSubmit; todd draft finish "$TODD_TASK_ID"; hook Stop ;;
            esac
            while read -r line; do
                case "$line" in
                exit) exit 3 ;;
                finish) todd grill finish "$TODD_TASK_ID"; hook Stop ;;
                ask) hook PermissionRequest ;;
                say) hook UserPromptSubmit ;;
                esac
            done
            """
        let executable = bin.appending(path: "claude")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let cli = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "todd").path
        let path = "\(bin.path):/usr/bin:/bin"
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            chat: ChatController(paths: scratch.store.paths, cli: cli, startupLimit: .milliseconds(300), loadEnvironment: { ["PATH": path] }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] }),
            workspaces: WorkspaceController(tasks: scratch.store, loadEnvironment: { [:] })
        )
    }

    private final class Marker {}

    @Test func doesNotGiveTheClipboardToTheTerminal() throws {
        let view = ChatTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let delegate = try #require(view.terminalDelegate)
        #expect(delegate !== view)
        #expect(delegate.clipboardRead(source: view) == nil)
        let before = NSPasteboard.general.changeCount
        delegate.clipboardCopy(source: view, content: Data("すり替え".utf8))
        #expect(NSPasteboard.general.changeCount == before)
    }

    @Test func doesNotStartCodexWithCommandsFromTheSharedFolder() async throws {
        let folder = scratch.store.paths.dataRoot.appending(path: ".codex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: scratch.root.appending(path: "bin/claude"), to: scratch.root.appending(path: "bin/codex"))
        await model.start()
        chat.open(agent: .codex)
        #expect(await eventually { tab(.manual).flatMap { chat.stopped[$0.id] }?.contains(".codex") == true })
        #expect(await eventually { !starts().isEmpty })
        #expect(starts().count == 1)
        chat.stop()
    }

    private func tab(_ kind: ChatTab.Kind) -> ChatTab? { chat.tabs.first { $0.kind == kind } }
    private func type(_ text: String, _ kind: ChatTab.Kind) throws {
        let tab = try #require(tab(kind))
        try #require(chat.terminal(tab.id)).view.send(txt: text + "\n")
    }
    private func starts() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.hasPrefix("start") }.map(String.init)
    }

    @Test func residentChatRunsAndCanRestart() async throws {
        await model.start()
        defer { chat.stop() }
        #expect(await eventually { chat.selectedTab?.kind == .resident && chat.selectedTab?.session == "s" })
        let resident = try #require(tab(.resident))
        let terminal = try #require(chat.terminal(resident.id))
        #expect(await eventually {
            terminal.view.selectAll(nil)
            return terminal.view.getSelection()?.contains("端末の表示") == true
        })
        try type("exit", .resident)
        #expect(await eventually { chat.stopped.values.first == "AIが終了しました(終了コード 3)" })
        chat.reset(resident.id, agent: .claude)
        #expect(await eventually { starts().count == 2 && chat.stopped.isEmpty })
    }

    @Test func draftClosesOnSuccessAndStaysOnFailure() async throws {
        await model.start()
        defer { chat.stop() }
        model.addTask(title: "", parent: nil, request: "仕様を調べる\n詳しく", assist: .draft)
        #expect(await eventually { model.selectedTask?.title == "仕様を調べる" })
        #expect(await eventually { starts().contains { $0.contains("todd-draft") } && tab(.draft) == nil })
        #expect(chat.selectedTab?.kind == .resident)

        model.addTask(title: "二つ目", parent: nil, request: "失敗", assist: .draft)
        #expect(await eventually { chat.draftStates.values.first == .failed })
        let task = try #require(model.selectedTask?.id)
        #expect(chat.draftStates[task] == .failed)
        // やり直すと、前回の依頼がもう一度渡る。
        let failed = try #require(tab(.draft)?.id)
        chat.startDraft(task, agent: .claude)
        #expect(await eventually { tab(.draft).map { $0.id != failed && $0.hasFailed } == true })
    }

    @Test func showsWhenTheAgentAsksBeforeStarting() async throws {
        await model.start()
        defer { chat.stop() }
        model.addTask(title: "確認", parent: nil, request: "信頼", assist: .draft)
        #expect(await eventually { tab(.draft).map(chat.isWaitingToStart) == true })
        #expect(chat.selectedTab.map(chat.isWaitingToStart) == false)
        try type("yes", .draft)
        #expect(await eventually { tab(.draft) == nil })
    }

    @Test func grillOpensInFrontAndClosesWhenFinished() async throws {
        await model.start()
        defer { chat.stop() }
        let task = try scratch.store.add(title: "決める")
        chat.startGrill(task.id, agent: .claude)
        #expect(await eventually { chat.selectedTab?.kind == .grill && chat.selectedTab?.session == "s" })
        try type("ask", .grill)
        #expect(await eventually { tab(.grill)?.needsPermission == true })
        try type("finish", .grill)
        #expect(await eventually { tab(.grill) == nil && chat.selectedTab?.kind == .resident })
    }

    @Test func conversationsResumeInTheNextLaunch() async throws {
        await model.start()
        #expect(await eventually { chat.selectedTab?.session == "s" })
        try type("say", .resident)
        #expect(await eventually { tab(.resident)?.hasConversation == true })
        chat.stop()
        let count = starts().count

        await chat.start(agent: .claude)
        defer { chat.stop() }
        #expect(await eventually { starts().count == count + 1 && starts().last?.hasSuffix("--resume s") == true })
    }

    @Test func anotherAppCannotRunTheSameChats() async throws {
        let claim = try ChatStore(paths: scratch.store.paths).claimApp()
        await model.start()
        #expect(chat.unavailable != nil && chat.tabs.isEmpty)
        withExtendedLifetime(claim) {}
    }
}
