import Foundation
import Yams

/// プラグインとやり取りする、形を決めない値。専用キーの中身に使う。
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case boolean(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .boolean(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .boolean(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// frontmatterに書かれた値。引用符のない数値と真偽値は、その型にする。
    init(_ node: Node) {
        switch node {
        case .scalar(let scalar):
            guard scalar.style == .plain else { self = .string(scalar.string); return }
            if ["", "~", "null"].contains(scalar.string) {
                self = .null
            } else if ["true", "false"].contains(scalar.string) {
                self = .boolean(scalar.string == "true")
            } else if let value = Int(scalar.string), String(value) == scalar.string {
                self = .integer(value)
            } else if let value = Double(scalar.string), value.isFinite, String(value) == scalar.string {
                self = .number(value)
            } else {
                self = .string(scalar.string)
            }
        case .sequence(let sequence): self = .array(sequence.map(JSONValue.init))
        case .mapping(let mapping):
            self = .object(Dictionary(mapping.map { ($0.key.string ?? "", JSONValue($0.value)) }, uniquingKeysWith: { $1 }))
        default: self = .null
        }
    }

    /// 外部から来た文字列なので、表示を乱す文字を取り除いた形
    var cleaned: JSONValue {
        switch self {
        case .string(let value): .string(Self.clean(value))
        case .array(let values): .array(values.map(\.cleaned))
        case .object(let values): .object(Dictionary(values.map { (TimelineStore.singleLine($0.key, limit: 100), $0.value.cleaned) }, uniquingKeysWith: { $1 }))
        default: self
        }
    }

    private static func clean(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .format where scalar.value != 0x200D: continue
            case .control, .lineSeparator, .paragraphSeparator: result.append(scalar == "\n" ? "\n" : " ")
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    /// 専用キー1つの大きさの上限(JSONにしたときのバイト数)
    static let sizeLimit = 20_000

    /// frontmatterに書くノード。`null` はキーを消すので `nil`。大きすぎる値は断る。
    func node() throws -> Node? {
        guard self != .null else { return nil }
        let value = cleaned
        guard try JSONEncoder().encode(value).count <= Self.sizeLimit else {
            throw ToddError(.failed, "frontmatterに書く値が大きすぎます(\(Self.sizeLimit)バイトまで)")
        }
        return value.yaml
    }

    private var yaml: Node {
        switch self {
        case .null: YAMLMapping.plain("null")
        case .boolean(let value): YAMLMapping.plain(String(value))
        case .integer(let value): YAMLMapping.plain(String(value))
        case .number(let value): YAMLMapping.plain(String(value))
        case .string(let value): YAMLMapping.scalar(value)
        case .array(let values): .sequence(Node.Sequence(values.map(\.yaml), Tag(.seq), values.isEmpty ? .flow : .block))
        case .object(let values):
            .mapping(Node.Mapping(values.sorted { $0.key < $1.key }.map { (YAMLMapping.scalar($0.key), $0.value.yaml) }, Tag(.map), values.isEmpty ? .flow : .block))
        }
    }
}
