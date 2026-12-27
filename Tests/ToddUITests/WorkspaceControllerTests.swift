import Foundation
import Testing
@testable import ToddCore
@testable import ToddUI

@MainActor
@Suite struct WorkspaceControllerTests {
    let scratch: Scratch
    let model: AppModel
    var workspaces: WorkspaceController { model.workspaces }

    /// 起動するとすぐ作業中になり、`done` を置くと作業を終える `herdr`。
    init() throws {
        scratch = try Scratch()
        let bin = scratch.root.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let herdr = bin.appending(path: "herdr")
        try """
            #!/bin/sh
            root='\(scratch.root.path)'
            case "$1 $2" in
            'workspace create') echo "$4" > "$root/folder"; echo '{"result":{"workspace":{"workspace_id":"w1"}}}' ;;
            'workspace list') echo '{"result":{"workspaces":[{"workspace_id":"w1"}]}}' ;;
            'pane list') echo '{"result":{"panes":[{"pane_id":"w1:p1","workspace_id":"w1","cwd":"'"$(cat "$root/folder")"'"}]}}' ;;
            'agent start') touch "$root/started"; echo '{}' ;;
            'agent list')
                state=working; [ -f "$root/done" ] && state=done
                if [ -f "$root/started" ]; then echo '{"result":{"agents":[{"workspace_id":"w1","agent_status":"'$state'"}]}}'
                else echo '{"result":{"agents":[]}}'; fi ;;
            *) echo '{}' ;;
            esac
            """.write(to: herdr, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: herdr.path)
        let environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
        model = try AppModel(
            store: scratch.store, defaults: scratch.defaults,
            chat: ChatController(paths: scratch.store.paths, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] }),
            workspaces: WorkspaceController(tasks: scratch.store, interval: 0.1, loadEnvironment: { environment })
        )
    }

    @Test func startsAfterAskingAndFollowsTheAgent() async throws {
        let item = try scratch.store.add(title: "調べる")
        await model.refresh()
        await workspaces.start()
        defer { workspaces.stop() }
        model.start(item)
        #expect(model.startRequest?.item == item && workspaces.working.isEmpty)

        model.startWorkspace(item, repository: nil)
        #expect(await eventually { workspaces.workspaces[item.id] != nil && workspaces.working.isEmpty })
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .ai })
        try Data().write(to: scratch.root.appending(path: "done"))
        #expect(await eventually { model.snapshot?[item.id]?.waiting == .owner })

        workspaces.clean(item.id)
        #expect(await eventually { workspaces.workspaces.isEmpty && workspaces.working.isEmpty })
        #expect(FileManager.default.fileExists(atPath: scratch.store.paths.workFolder(item.id).appending(path: ".todd/request.md").path))
    }

    @Test func remembersTheRepositoryTheOwnerChose() async throws {
        let repository = scratch.root.appending(path: "repo", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: repository.appending(path: ".git"), withIntermediateDirectories: true)
        let parent = try scratch.store.add(title: "親", repository: repository.path)
        let child = try scratch.store.add(title: "子", to: .parent(parent.id))
        await model.refresh()
        // 同期で届いた設定だけでは始めず、オーナーに確かめる。
        model.start(parent)
        #expect(model.startRequest?.repository == repository.path)
        model.startRequest = nil
        model.start(child)
        #expect(model.startRequest?.repository == repository.path)
        model.startWorkspace(child, repository: repository.path)
        #expect(await eventually { model.snapshot?[child.id]?.repository != nil })
        #expect(try RepositoryApprovals(paths: scratch.store.paths).path(of: RepositoryApprovals.abbreviate(repository.path)) != nil)
        #expect(await eventually { workspaces.working.isEmpty })
    }
}
