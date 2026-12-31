import Yams

/// 項目の順序と、TODDが知らない項目を保ったまま書き換えられるYAMLのマッピング。
struct YAMLMapping {
    private(set) var node = Node.Mapping([], Tag(.map), .block)

    init() {}

    init(_ node: Node.Mapping) {
        self.node = node
    }

    init(parsing yaml: String) throws {
        let root: Node?
        do {
            root = try Yams.compose(yaml: yaml)
        } catch {
            throw ToddError(.failed, "YAMLを読み取れません: \(error)")
        }
        switch root {
        case nil: break
        case .mapping(let mapping)?: node = mapping
        case .scalar(let scalar)? where scalar.string.isEmpty: break
        default: throw ToddError(.failed, "YAMLの最上位が「項目: 値」の形になっていません")
        }
    }

    func serialized() throws -> String {
        if node.isEmpty { return "" }
        return try Yams.serialize(node: .mapping(node), width: -1, allowUnicode: true)
    }

    /// 値の型に関係なく、書かれている文字列を返す。空の値は `nil` とみなす。
    subscript(key: String) -> String? {
        get {
            guard case .scalar(let scalar)? = self[node: key], !scalar.string.isEmpty else { return nil }
            if scalar.style == .plain, ["~", "null"].contains(scalar.string) { return nil }
            return scalar.string
        }
        set {
            self[node: key] = newValue.map(Self.scalar)
        }
    }

    var keys: [String] { node.keys.compactMap(\.string) }

    subscript(node key: String) -> Node? {
        get { node[Node(key)] }
        set { node[Node(key)] = newValue }
    }

    /// 日付や数値と紛らわしい文字列でも、読み戻したときに同じ文字列になるノード。
    static func scalar(_ string: String) -> Node {
        Node(string, Tag(.str), needsQuotes(string) ? .doubleQuoted : .any)
    }

    /// 引用符を付けない値。日付や日時のように、そのまま書きたいものに使う。
    static func plain(_ string: String) -> Node {
        Node(string, Tag(.implicit), .plain)
    }

    private static func needsQuotes(_ string: String) -> Bool {
        if string.isEmpty { return true }
        if UUIDv7.isValid(string) { return false }
        if ["true", "false", "yes", "no", "on", "off", "null", "~", "y", "n"].contains(string.lowercased()) { return true }
        // 数値、日付、特殊な数値として解釈されうるものを囲む。
        return string.wholeMatch(of: /[-+.]?[0-9][0-9A-Fa-fxob_:.,eE+\-TZ ]*|[-+]?\.(inf|Inf|INF)|\.(nan|NaN|NAN)/) != nil
    }
}
