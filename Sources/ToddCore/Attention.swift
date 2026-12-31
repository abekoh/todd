/// 作業のAIが止まり、オーナーに知らせる理由。
public enum Attention: String, Sendable {
    /// 許可か回答を待っている
    case blocked
    /// 応答を終えた
    case finished
    /// エラーで応答が終わったか、AIが異常終了した
    case failed
}

/// AIの状態の変化から、知らせる停止を選ぶ。
///
/// 状態は、端末のプラグインとhookの両方から、少しずれて届く。同じ停止で2度知らせないように、
/// 前に知らせたものと、そのあとでAIが動き出した回数を覚えておく。
public struct AttentionTracker: Sendable {
    public struct Observation: Sendable {
        public enum State: Equatable, Sendable { case working, unknown, stopped(Attention) }

        let id: String
        let state: State
        /// hookが数えた、AIが動き出した回数。問い合わせの間に動いて止まったことにも気付くために使う。
        let resumes: Int
        /// オーナーが止めたか
        let isQuiet: Bool
    }

    private struct Record {
        var last: Attention?, resumes: Int
        /// 見始めてから動いたか。会話を再開しただけのAIを、応答を終えたものと取り違えないために使う。
        var hasWorked = false
    }
    private var records: [String: Record] = [:]
    /// 初めの1回は、アプリが動いていない間に止まったものなので、知らせない。
    public private(set) var isReady = false

    public init() {}

    /// AIを起動し直したので、前のAIの記録を忘れる。
    public mutating func forget(_ id: String) { records[id] = nil }

    public mutating func update(_ observations: [Observation]) -> [(id: String, attention: Attention)] {
        defer { isReady = true }
        var result: [(id: String, attention: Attention)] = [], next: [String: Record] = [:]
        for observation in observations {
            var record = records[observation.id] ?? Record(last: nil, resumes: observation.resumes)
            if observation.resumes != record.resumes || observation.state == .working {
                record.last = nil
                record.hasWorked = true
            }
            record.resumes = observation.resumes
            if case .stopped(let attention) = observation.state, attention != record.last {
                record.last = attention
                if isReady, !observation.isQuiet, record.hasWorked || attention != .finished { result.append((observation.id, attention)) }
            }
            next[observation.id] = record
        }
        records = next
        return result
    }
}

extension AttentionTracker.Observation {
    /// TODDが起動したAI。`isStuck` は、起動時の確認で止まっていそうか。
    public init(_ tab: ChatTab, _ agent: RunningAgent, isStuck: Bool) {
        let state: State = switch agent.state {
        case .working: .working
        case .blocked: .stopped(.blocked)
        // hookが届いているのに終わりが届いていなければ、もうすぐ届くか、オーナーが中断したかのどちらかである。
        case .done: tab.hasStarted && tab.isWorking ? .unknown : .stopped(tab.outcome == .failed ? .failed : .finished)
        case .idle: .unknown
        case nil: isStuck ? .stopped(.blocked) : .unknown
        }
        self.init(id: tab.id, state: state, resumes: tab.resumes, isQuiet: tab.outcome == .interrupted && agent.state == .done)
    }

    /// 作業場でオーナーが自分で開いたAI
    public init(_ session: AgentSession) {
        let state: State = if session.hasCrashed {
            session.isWorking ? .stopped(.failed) : .unknown
        } else {
            switch session.state {
            case .working: .working
            case .blocked: .stopped(.blocked)
            case .done: .stopped(session.outcome == .failed ? .failed : .finished)
            case .idle, nil: .unknown
            }
        }
        self.init(id: session.id, state: state, resumes: session.resumes, isQuiet: session.outcome == .interrupted)
    }
}
