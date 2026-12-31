import Foundation
import Testing
@testable import ToddCore

@Suite struct RepositoryApprovalsTests {
    let root = URL.temporaryDirectory.appending(path: "todd-approvals-\(UUIDv7.generate())", directoryHint: .isDirectory)
    let approvals: RepositoryApprovals
    private let files = FileManager.default

    init() throws {
        approvals = RepositoryApprovals(paths: ToddPaths(dataRoot: root.appending(path: "data"), localRoot: root.appending(path: "local")))
        for name in ["repo", "other", "data/repo", "local"] {
            try files.createDirectory(at: root.appending(path: name + (name == "local" ? "" : "/.git")), withIntermediateDirectories: true)
        }
    }

    private func path(_ name: String) -> String { root.appending(path: name).path }
    private func link(_ name: String, to target: String) throws {
        try files.createSymbolicLink(atPath: path(name), withDestinationPath: path(target))
    }

    @Test func remembersWhereTheLinkPointed() throws {
        try link("link", to: "repo")
        try approvals.approve("name", at: path("link"))
        try files.removeItem(atPath: path("link"))
        try link("link", to: "other")
        #expect(try approvals.path(of: "name") == RepositoryApprovals.canonical(path("repo")))
        // 認めた場所そのものがリンクに変わったら、使わない。
        try files.moveItem(atPath: path("repo"), toPath: path("moved"))
        try link("repo", to: "data/repo")
        #expect(try approvals.path(of: "name") == nil)
    }

    @Test func rejectsRepositoriesInSharedFolders() throws {
        try link("link", to: "data/repo")
        try files.createDirectory(atPath: path("linked-git"), withIntermediateDirectories: true)
        try link("linked-git/.git", to: "data/repo/.git")
        for name in ["data/repo", "link", "linked-git"] {
            #expect(throws: ToddError.self) { try approvals.approve("name", at: path(name)) }
        }
        // 大文字と小文字を区別しないディスクでは、書き方を変えても同じ場所になる。
        if files.fileExists(atPath: path("DATA/repo")) {
            #expect(throws: ToddError.self) { try approvals.approve("name", at: path("DATA/repo")) }
        }
        #expect(try approvals.path(of: "name") == nil)
    }
}
