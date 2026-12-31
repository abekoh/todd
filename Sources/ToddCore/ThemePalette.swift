import Foundation

/// `#1E1E2E` の形で書く色。
public struct HexColor: Hashable, Sendable {
    public let red: Int, green: Int, blue: Int

    public init(red: Int, green: Int, blue: Int) {
        func clamp(_ value: Int) -> Int { min(max(value, 0), 255) }
        (self.red, self.green, self.blue) = (clamp(red), clamp(green), clamp(blue))
    }

    /// `#` は省ける。
    public init?(_ text: String) {
        guard let match = text.wholeMatch(of: /#?([0-9A-Fa-f]{6})/), let value = Int(match.1, radix: 16) else { return nil }
        self.init(red: value >> 16, green: value >> 8 & 0xFF, blue: value & 0xFF)
    }

    public var text: String { String(format: "#%02X%02X%02X", red, green, blue) }

    /// 黒い文字より、白い文字の方が読みやすい色か。
    public var isDark: Bool {
        func linear(_ value: Int) -> Double {
            let value = Double(value) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue) < 0.179
    }
}

/// 画面の各部分の色を、すべて決めた配色。
public struct ThemePalette: Equatable, Sendable {
    /// 並びは、TODDの配色の文字列の順でもある。
    public enum Role: String, CaseIterable, Sendable { case background, sidebar, text, accent, selectionText, attention }

    private var colors: [Role: HexColor]

    public init(_ color: (Role) -> HexColor) {
        colors = Dictionary(uniqueKeysWithValues: Role.allCases.map { ($0, color($0)) })
    }

    public subscript(role: Role) -> HexColor {
        get { colors[role]! }
        set { colors[role] = newValue }
    }

    /// 貼り付けて使う文字列
    public var text: String { Role.allCases.map { self[$0].text }.joined(separator: ",") }

    /// TODDかSlackの、カンマで区切った配色の文字列を読む。
    ///
    /// Slackの並びは、サイドバーの背景、メニューの背景、選択中の項目、その文字、マウスを載せた項目、文字、
    /// 在席の印、通知のバッジ、上部の背景、上部の文字で、古いものには最後の2色がない。
    /// Slackの配色に本文の背景はないので、文字との組み合わせが確かなサイドバーの背景を使う。
    public init(parsing text: String) throws {
        let parts = text.split { $0.isWhitespace || $0 == "," || $0 == "`" }
        let colors = try parts.map { part in
            guard let color = HexColor(String(part)) else {
                throw ToddError(.invalidInput, "カラーコードとして読み取れません: \(Plugin.visible(String(part.prefix(40))))")
            }
            return color
        }
        switch colors.count {
        case Role.allCases.count:
            self.init { colors[Role.allCases.firstIndex(of: $0)!] }
        case 8, 10:
            self.init { role in
                switch role {
                case .background, .sidebar: colors[0]
                case .text: colors[5]
                case .accent: colors[2]
                case .selectionText: colors[3]
                case .attention: colors[7]
                }
            }
        default:
            throw ToddError(.invalidInput, "Slackの配色は8色か10色、TODDの配色は6色で指定してください(いまは\(colors.count)色)")
        }
    }

    private init(_ text: StaticString) { try! self.init(parsing: "\(text)") }

    // https://github.com/catppuccin/palette の base、mantle、text、mauve、base、peach
    static let latte = ThemePalette("#EFF1F5,#E6E9EF,#4C4F69,#8839EF,#EFF1F5,#FE640B" as StaticString)
    static let frappe = ThemePalette("#303446,#292C3C,#C6D0F5,#CA9EE6,#303446,#EF9F76" as StaticString)
    static let macchiato = ThemePalette("#24273A,#1E2030,#CAD3F5,#C6A0F6,#24273A,#F5A97F" as StaticString)
    static let mocha = ThemePalette("#1E1E2E,#181825,#CDD6F4,#CBA6F7,#1E1E2E,#FAB387" as StaticString)

    /// 読めない色は、Latteの色で補う。
    init(_ yaml: YAMLMapping) {
        self.init { role in yaml[role.rawValue].flatMap(HexColor.init) ?? Self.latte[role] }
    }

    var yaml: YAMLMapping {
        var result = YAMLMapping()
        for role in Role.allCases { result[role.rawValue] = self[role].text }
        return result
    }
}

extension AppearanceConfiguration {
    /// 色がすべて決まっている配色。明るさに合わせて変わる配色では `nil`。
    public var palette: ThemePalette? {
        switch theme {
        case .standard, .sepia, .ocean, .forest: nil
        case .latte: .latte
        case .frappe: .frappe
        case .macchiato: .macchiato
        case .mocha: .mocha
        case .custom: colors ?? .latte
        }
    }

    /// 自分で指定した配色に切り替える。
    public mutating func use(_ palette: ThemePalette) { (theme, colors) = (.custom, palette) }
}
