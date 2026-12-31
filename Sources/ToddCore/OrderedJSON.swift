import Foundation

/// キーの順序と値の書き方を保つJSON。
///
/// オーナーがGitで管理している設定ファイルを書き換えるので、変えた場所のほかに差分を出さないようにする。
indirect enum OrderedJSON: Equatable {
    case object([Member])
    case array([OrderedJSON])
    /// 文字列、数値、真偽値、null。書かれていたとおりに持つ。
    case scalar(String)

    struct Member: Equatable {
        let key: String, rawKey: String
        var value: OrderedJSON
    }

    init(_ data: Data) throws {
        // 厳密な検査は標準のライブラリに任せ、ここでは区切りだけを読む。
        _ = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        var parser = Parser(bytes: Array(data))
        self = try parser.value()
    }

    static func string(_ text: String) -> OrderedJSON { .scalar(quoted(text)) }

    private static func quoted(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try! encoder.encode(text), as: UTF8.self)
    }

    var text: String? {
        guard case .scalar(let raw) = self, raw.hasPrefix("\"") else { return nil }
        return try? JSONDecoder().decode(String.self, from: Data(raw.utf8))
    }

    var elements: [OrderedJSON]? { if case .array(let elements) = self { elements } else { nil } }
    var members: [Member]? { if case .object(let members) = self { members } else { nil } }

    /// オブジェクトの値。`nil` を入れるとキーを消し、新しいキーは末尾に加える。
    subscript(key: String) -> OrderedJSON? {
        get { members?.first { $0.key == key }?.value }
        set {
            guard var members else { return }
            let index = members.firstIndex { $0.key == key }
            switch (index, newValue) {
            case (let index?, let value?): members[index].value = value
            case (let index?, nil): members.remove(at: index)
            case (nil, let value?): members.append(Member(key: key, rawKey: Self.quoted(key), value: value))
            case (nil, nil): return
            }
            self = .object(members)
        }
    }

    /// 2文字の字下げで書く。Claude CodeとCodexが自分で書くときと同じ形にする。
    func formatted(_ indent: String = "") -> String {
        let inner = indent + "  "
        switch self {
        case .scalar(let raw): return raw
        case .array(let elements):
            guard !elements.isEmpty else { return "[]" }
            return "[\n" + elements.map { inner + $0.formatted(inner) }.joined(separator: ",\n") + "\n\(indent)]"
        case .object(let members):
            guard !members.isEmpty else { return "{}" }
            return "{\n" + members.map { "\(inner)\($0.rawKey): \($0.value.formatted(inner))" }.joined(separator: ",\n") + "\n\(indent)}"
        }
    }

    /// 正しいJSONだと確かめてから使う。
    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        private mutating func skip() { while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 } }

        /// 空白を飛ばした次の文字。UTF-8の印(BOM)があるなど、読めない形なら断る。
        private mutating func peek() throws -> UInt8 {
            skip()
            guard index < bytes.count else { throw ToddError(.failed, "JSONとして読み取れません") }
            return bytes[index]
        }

        private mutating func raw() throws -> String {
            let start = index
            if try peek() == UInt8(ascii: "\"") {
                index += 1
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
                index += 1
            } else {
                while index < bytes.count, !" \n\r\t,]}:".utf8.contains(bytes[index]) { index += 1 }
            }
            guard index > start, index <= bytes.count else { throw ToddError(.failed, "JSONとして読み取れません") }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        mutating func value() throws -> OrderedJSON {
            switch try peek() {
            case UInt8(ascii: "{"):
                index += 1
                var members: [Member] = []
                while try peek() != UInt8(ascii: "}") {
                    if bytes[index] == UInt8(ascii: ",") { index += 1 }
                    _ = try peek()
                    let rawKey = try raw(), key = OrderedJSON.scalar(rawKey).text ?? rawKey
                    guard try peek() == UInt8(ascii: ":") else { throw ToddError(.failed, "JSONとして読み取れません") }
                    index += 1
                    members.append(Member(key: key, rawKey: rawKey, value: try value()))
                }
                index += 1
                return .object(members)
            case UInt8(ascii: "["):
                index += 1
                var elements: [OrderedJSON] = []
                while try peek() != UInt8(ascii: "]") {
                    if bytes[index] == UInt8(ascii: ",") { index += 1 }
                    elements.append(try value())
                }
                index += 1
                return .array(elements)
            default:
                return .scalar(try raw())
            }
        }
    }
}
