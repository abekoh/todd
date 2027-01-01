import Foundation

/// herdr core(`hc` コマンド)の呼び出し。
struct HerdrCore {
    struct Terminal: Decodable {
        struct Status: Decodable { let state: String }

        let address: String
        let argv: [String]?
        let state: String
        let labels: [String: String]?
        /// AIが自分で伝えた状態。Codexのように伝えないAIでは `nil` になる。
        let status: Status?
        /// 終えた応答の数
        let turn: Int?
        let exitCode: Int?
        /// 終わった理由。`kill` やHerdr.appの操作で止めると `killed` になる。
        let reason: String?
    }

    struct Size: Codable { let cols: Int, rows: Int }

    let environment: [String: String]

    func executable() throws -> String {
        guard let path = Command.locate("hc", in: environment) else { throw Failure(message: "hc コマンドが見つかりません") }
        return path
    }

    /// `hc ls` の出力にはラベルが含まれないので、APIで尋ねる。
    func terminals() throws -> [Terminal] {
        struct Parameters: Encodable { let all = true }
        struct Output: Decodable { let terminals: [Terminal] }
        return try call("terminal.list", Parameters(), as: Output.self).terminals
    }

    /// 端末を作り、プログラムを起動する。
    ///
    /// `hc run` には環境変数を渡す引数がない。コマンドに書くと一覧に表示されるので、APIで渡す。
    func start(
        _ arguments: [String], name: String, folder: String, environment: [String: String], labels: [String: String], size: Size
    ) throws -> Terminal {
        struct Parameters: Encodable {
            let argv: [String], name: String, cwd: String, env: [String: String], labels: [String: String], size: Size
        }
        return try call(
            "terminal.run", Parameters(argv: arguments, name: name, cwd: folder, env: environment, labels: labels, size: size), as: Terminal.self
        )
    }

    func label(_ address: String, _ labels: [String: String]) throws {
        struct Parameters: Encodable { let terminal: String, labels: [String: String] }
        struct Ignored: Decodable {}
        _ = try call("terminal.label", Parameters(terminal: address, labels: labels), as: Ignored.self)
    }

    /// 文を貼り付けてEnterを押す。打つ直前にAIが許可を待っていれば、何も打たずに `false` を返す。
    /// `onlyIfIdle` なら、動き出していたときも打たない。hcは `done` を条件に指定できないので、`idle` のときだけ使える。
    ///
    /// 端末で書きかけの文があれば、hcが最大60秒待ってから送る。
    func send(_ text: String, to address: String, onlyIfIdle: Bool) throws -> Bool {
        struct Parameters: Encodable {
            let terminal: String, text: String, condition: String?
            enum CodingKeys: String, CodingKey { case terminal, text, condition = "if" }
        }
        struct Ignored: Decodable {}
        do {
            _ = try call("terminal.send", Parameters(terminal: address, text: text, condition: onlyIfIdle ? "idle" : nil), as: Ignored.self, timeout: 80)
            return true
        } catch let error as Refusal where ["blocked", "status_mismatch"].contains(error.kind) {
            return false
        }
    }

    /// hcが、理由を示して断った。
    private struct Refusal: Error { let kind: String }

    func kill(_ address: String) throws { try run(["kill", address, "--json"]) }
    func remove(_ address: String) throws { try run(["rm", address, "--json"]) }

    private struct Call<Parameters: Encodable>: Encodable { let jsonrpc = "2.0", id = 1, method: String, params: Parameters }
    private struct Reply<Value: Decodable>: Decodable {
        struct Problem: Decodable {
            struct Detail: Decodable { let kind: String? }
            let message: String, data: Detail?
        }
        let result: Value?, error: Problem?
    }

    /// 標準入出力でAPIを1回呼ぶ。1行に1つのJSONを書くと、1行で返る。
    private func call<Value: Decodable>(_ method: String, _ parameters: some Encodable, as type: Value.Type, timeout: TimeInterval = 15) throws -> Value {
        let input = try JSONEncoder().encode(Call(method: method, params: parameters)) + Data("\n".utf8)
        let output = try run(["connect"], input: input, timeout: timeout), decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let reply: Reply<Value>
        do {
            reply = try decoder.decode(Reply<Value>.self, from: output)
        } catch {
            throw Failure(message: "hcの応答を読み取れません: \(error)")
        }
        guard let result = reply.result else {
            if method == "terminal.send", let kind = reply.error?.data?.kind, ["blocked", "status_mismatch"].contains(kind) { throw Refusal(kind: kind) }
            throw Failure(message: "hcが失敗しました: \(reply.error?.message ?? "応答がありません")")
        }
        return result
    }

    @discardableResult
    private func run(_ arguments: [String], input: Data? = nil, timeout: TimeInterval = 15) throws -> Data {
        let result = try Command.run(executable(), arguments, environment: environment, input: input, timeout: timeout)
        guard result.status == 0 else {
            struct Problem: Decodable {
                struct Detail: Decodable { let message: String }
                let error: Detail
            }
            let message = (try? JSONDecoder().decode(Problem.self, from: result.error))?.error.message
                ?? String(decoding: result.error.suffix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: "hcが失敗しました: \(message)")
        }
        return result.output
    }
}
