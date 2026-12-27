/// 利用者に見せるエラー。CLIの終了コードは `code` から決まる。
public struct ToddError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Code: String, Sendable {
        /// 実行時のエラー
        case failed
        /// 引数や入力値の誤り
        case invalidInput
        /// 対象が見つからない
        case notFound
        /// 明示的な指定が必要
        case confirmationRequired
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
}
