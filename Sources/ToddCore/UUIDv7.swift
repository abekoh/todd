import Foundation

/// UUIDv7の生成と検査。TODDのIDはすべて小文字の文字列で扱う。
public enum UUIDv7 {
    public static func generate(at date: Date = Date()) -> String {
        var generator = SystemRandomNumberGenerator()
        return generate(at: date, using: &generator)
    }

    static func generate(at date: Date, using generator: inout some RandomNumberGenerator) -> String {
        let milliseconds = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        let high = (milliseconds & 0xFFFF_FFFF_FFFF) << 16
            | 0x7000
            | UInt64.random(in: 0...0xFFF, using: &generator)
        let low = 0x8000_0000_0000_0000
            | UInt64.random(in: 0...0x3FFF_FFFF_FFFF_FFFF, using: &generator)

        let hex = pad(high) + pad(low)
        var parts: [Substring] = []
        var rest = hex[...]
        for length in [8, 4, 4, 4, 12] {
            parts.append(rest.prefix(length))
            rest = rest.dropFirst(length)
        }
        return parts.joined(separator: "-")
    }

    public static func isValid(_ string: String) -> Bool {
        string.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil
    }

    /// 作られた時刻
    static func date(of id: String) -> Date? {
        guard isValid(id), let milliseconds = UInt64(id.replacing("-", with: "").prefix(12), radix: 16) else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    private static func pad(_ value: UInt64) -> String {
        let hex = String(value, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
}
