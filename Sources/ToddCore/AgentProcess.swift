import Darwin
import Foundation

/// hookを呼んだAIのプロセス。
public struct AgentProcess: Equatable, Sendable {
    let id: Int32
    /// 番号は使い回されるので、起動した時刻も覚える。
    let startedAt: Int
    /// AIがさらに起動したAIか。その状況は、もとのAIのものとして扱わない。
    let isNested: Bool

    /// `todd hook` の親をたどって探す。見つからなければ `nil`。
    public static func current() -> AgentProcess? {
        var id = getppid(), found: (id: Int32, startedAt: Int)?
        while id > 1, let info = info(id) {
            if isAgent(id) {
                if let found { return AgentProcess(id: found.id, startedAt: found.startedAt, isNested: true) }
                found = (id, info.startedAt)
            }
            id = info.parent
        }
        return found.map { AgentProcess(id: $0.id, startedAt: $0.startedAt, isNested: false) }
    }

    static func isRunning(_ id: Int32, startedAt: Int) -> Bool { info(id)?.startedAt == startedAt }

    private static func info(_ id: Int32) -> (parent: Int32, startedAt: Int)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(id, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (Int32(info.pbi_ppid), Int(info.pbi_start_tvsec))
    }

    private static func isAgent(_ id: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(id, &buffer, UInt32(buffer.count))
        guard length > 0 else { return false }
        let path = String(decoding: buffer[..<Int(length)], as: UTF8.self)
        // Claude Codeの実行ファイルの名前は、版の番号になっている。
        return ChatAgent.allCases.contains { path.hasSuffix("/\($0.rawValue)") } || path.contains("/claude/versions/")
    }
}
