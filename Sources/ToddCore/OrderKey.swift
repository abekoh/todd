/// 2つの値の間に新しい値を作れる、並び順の文字列(fractional indexing)。
///
/// 先頭の文字が整数部の長さを表す。`a` から `z` は0以上で2桁から27桁、`Z` から `A` は負で2桁から27桁になる。
/// 残りは小数部で、末尾に `0` を置かない。比較はUTF-8のバイト順で行う。
public enum OrderKey {
    private static let digits = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let zero = digits[0]
    private static let first = "a0"

    /// `lower` より大きく `upper` より小さいキーを返す。`nil` は端を表す。
    /// 引数が不正なキーか、`lower >= upper` なら `nil` を返す。
    public static func between(_ lower: String?, _ upper: String?) -> String? {
        if let lower, !isValid(lower) { return nil }
        if let upper, !isValid(upper) { return nil }
        if let lower, let upper, !precedes(lower, upper) { return nil }

        switch (lower, upper) {
        case (nil, nil):
            return first
        case (nil, let upper?):
            let bytes = Array(upper.utf8)
            let integer = integerPart(bytes)
            if bytes.count > integer.count { return string(integer) }
            if let previous = step(integer, by: -1) { return string(previous) }
            return string(integer + midpoint([], nil))
        case (let lower?, nil):
            let bytes = Array(lower.utf8)
            let integer = integerPart(bytes)
            if let next = step(integer, by: 1) { return string(next) }
            return string(integer + midpoint(Array(bytes[integer.count...]), nil))
        case (let lower?, let upper?):
            let low = Array(lower.utf8), high = Array(upper.utf8)
            let lowInteger = integerPart(low), highInteger = integerPart(high)
            let lowFraction = Array(low[lowInteger.count...])
            if lowInteger == highInteger {
                return string(lowInteger + midpoint(lowFraction, Array(high[highInteger.count...])))
            }
            if let next = step(lowInteger, by: 1), next.lexicographicallyPrecedes(high) {
                return string(next)
            }
            return string(lowInteger + midpoint(lowFraction, nil))
        }
    }

    public static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    public static func isValid(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard let head = bytes.first, let length = integerLength(head), bytes.count >= length,
              bytes.dropFirst().allSatisfy({ digits.contains($0) })
        else { return false }
        return bytes.count == length || bytes.last != zero
    }

    private static func integerLength(_ head: UInt8) -> Int? {
        switch head {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): Int(head - UInt8(ascii: "a")) + 2
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): Int(UInt8(ascii: "Z") - head) + 2
        default: nil
        }
    }

    private static func integerPart(_ bytes: [UInt8]) -> [UInt8] {
        Array(bytes.prefix(integerLength(bytes[0])!))
    }

    /// 整数部を1つ進めるか戻す。表せる範囲を超えたら `nil` を返す。
    private static func step(_ integer: [UInt8], by delta: Int) -> [UInt8]? {
        var body = Array(integer.dropFirst())
        let (wrapping, reset) = delta > 0 ? (digits.last!, zero) : (zero, digits.last!)
        for index in body.indices.reversed() {
            if body[index] == wrapping {
                body[index] = reset
            } else {
                body[index] = digits[digits.firstIndex(of: body[index])! + delta]
                return [integer[0]] + body
            }
        }
        // 桁があふれたので、先頭の文字を変えて桁数を合わせる。
        let head = integer[0]
        let next: UInt8
        switch (head, delta) {
        case (UInt8(ascii: "Z"), 1): next = UInt8(ascii: "a")
        case (UInt8(ascii: "a"), -1): next = UInt8(ascii: "Z")
        case (UInt8(ascii: "z"), 1), (UInt8(ascii: "A"), -1): return nil
        default: next = delta > 0 ? head + 1 : head - 1
        }
        return [next] + Array(repeating: reset, count: integerLength(next)! - 1)
    }

    /// 小数部 `lower` と `upper` の間の値。`upper` が `nil` なら上限なし。
    private static func midpoint(_ lower: [UInt8], _ upper: [UInt8]?) -> [UInt8] {
        if let upper {
            var common = 0
            while common < upper.count, (common < lower.count ? lower[common] : zero) == upper[common] {
                common += 1
            }
            if common > 0 {
                return Array(upper.prefix(common))
                    + midpoint(Array(lower.dropFirst(common)), Array(upper.dropFirst(common)))
            }
        }
        let low = lower.first.map { digits.firstIndex(of: $0)! } ?? 0
        let high = upper?.first.map { digits.firstIndex(of: $0)! } ?? digits.count
        if high - low > 1 { return [digits[(low + high) / 2]] }
        if let upper, upper.count > 1 { return [upper[0]] }
        return [digits[low]] + midpoint(Array(lower.dropFirst()), nil)
    }

    private static func string(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}
