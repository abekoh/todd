import AppKit
import SwiftUI
import ToddCore

extension AppearanceConfiguration.Mode {
    var name: String {
        switch self {
        case .system: "macOSに合わせる"
        case .light: "ライト"
        case .dark: "ダーク"
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension AppearanceConfiguration.Theme {
    var name: String {
        switch self {
        case .standard: "標準"
        case .sepia: "セピア"
        case .ocean: "オーシャン"
        case .forest: "フォレスト"
        case .latte: "Latte"
        case .frappe: "Frappé"
        case .macchiato: "Macchiato"
        case .mocha: "Mocha"
        case .custom: "カスタム"
        }
    }
}

extension ThemePalette.Role {
    var name: String {
        switch self {
        case .background: "背景"
        case .sidebar: "ツリーの背景"
        case .text: "文字"
        case .accent: "アクセント(選択中の行、リンク)"
        case .selectionText: "選択中の行の文字"
        case .attention: "注意の印"
        }
    }
}

extension HexColor {
    var color: NSColor { NSColor(srgbRed: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, alpha: 1) }

    /// 透けている色は、`background` の上に重ねた色にする。
    init(_ color: NSColor, over background: NSColor = .black) {
        let color = color.usingColorSpace(.sRGB) ?? .black, under = background.usingColorSpace(.sRGB) ?? .black, alpha = color.alphaComponent
        func mix(_ top: Double, _ bottom: Double) -> Int { Int(((top * alpha + bottom * (1 - alpha)) * 255).rounded()) }
        self.init(
            red: mix(color.redComponent, under.redComponent), green: mix(color.greenComponent, under.greenComponent),
            blue: mix(color.blueComponent, under.blueComponent)
        )
    }
}

/// 画面の各部分に使う色
extension AppearanceConfiguration {
    /// 詳細、チャット、タイムラインの背景
    var background: NSColor {
        switch theme {
        case .sepia: Self.color(light: 0xFAF4E6, dark: 0x262019)
        case .ocean: Self.color(light: 0xF1F6FB, dark: 0x14202B)
        case .forest: Self.color(light: 0xF2F7F0, dark: 0x18221A)
        default: palette?[.background].color ?? .textBackgroundColor
        }
    }

    /// ツリーの背景。標準では `nil` にし、macOSのサイドバーの素材をそのまま使う。
    var sidebar: NSColor? {
        switch theme {
        case .sepia: Self.color(light: 0xF1E8D3, dark: 0x1E1913)
        case .ocean: Self.color(light: 0xE2ECF5, dark: 0x0F1922)
        case .forest: Self.color(light: 0xE4EEE0, dark: 0x121B14)
        default: palette?[.sidebar].color
        }
    }

    /// 固定項目の欄の背景。文字を読みやすくするため、暗い配色では周りより暗くする。
    var field: NSColor { sidebar ?? Self.color(light: 0xF6F6F6, dark: 0x161616) }

    var text: NSColor { palette?[.text].color ?? .labelColor }
    var secondaryText: NSColor { palette?[.text].color.withAlphaComponent(0.68) ?? .secondaryLabelColor }
    var tertiaryText: NSColor { palette?[.text].color.withAlphaComponent(0.42) ?? .tertiaryLabelColor }
    var attention: NSColor { palette?[.attention].color ?? .systemOrange }

    /// SwiftUIの文字の色。`.secondary` なども、この色から作られる。
    var textStyle: AnyShapeStyle { palette == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(nsColor: text)) }

    /// リンクやボタンの色。macOSの設定に従うときは `nil`。
    var accentColor: NSColor? { usesPaletteAccent ? palette?[.accent].color : accent.color }
    /// 選択中の行の色
    var selection: NSColor? {
        // 配色で決めた色はそのまま使う。macOSの色には白い文字が載るので、少し暗くする。
        usesPaletteAccent ? accentColor : accentColor.map { $0.blended(withFraction: 0.15, of: .black) ?? $0 }
    }
    var selectionText: NSColor { usesPaletteAccent ? palette?[.selectionText].color ?? .white : .alternateSelectedControlTextColor }
    private var usesPaletteAccent: Bool { palette != nil && (theme == .custom || accent == .system) }

    /// 色が決まっている配色では、入力欄やメニューもその背景に合う明るさにする。
    var systemAppearance: NSAppearance? {
        palette.map { NSAppearance(named: $0[.background].isDark ? .darkAqua : .aqua) } ?? mode.appearance
    }

    /// いま見えている色。自分で指定するときの、最初の色に使う。
    func visiblePalette(in appearance: NSAppearance) -> ThemePalette {
        var result = palette ?? .init { _ in HexColor(red: 0, green: 0, blue: 0) }
        appearance.performAsCurrentDrawingAppearance {
            result = ThemePalette { role in
                switch role {
                case .background: HexColor(background)
                case .sidebar: HexColor(sidebar ?? .windowBackgroundColor)
                case .text: HexColor(text, over: background)
                case .accent: HexColor(selection ?? .controlAccentColor)
                case .selectionText: HexColor(selectionText)
                case .attention: HexColor(attention)
                }
            }
        }
        return result
    }

    private static func color(light: Int, dark: Int) -> NSColor {
        func color(_ hex: Int) -> NSColor { HexColor(red: hex >> 16, green: hex >> 8 & 0xFF, blue: hex & 0xFF).color }
        let (light, dark) = (color(light), color(dark))
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }
}

extension AppearanceConfiguration.Accent {
    var name: String {
        switch self {
        case .system: "macOSに合わせる"
        case .blue: "ブルー"
        case .purple: "パープル"
        case .pink: "ピンク"
        case .red: "レッド"
        case .orange: "オレンジ"
        case .yellow: "イエロー"
        case .green: "グリーン"
        case .gray: "グレー"
        }
    }

    /// `system` なら `nil`
    var color: NSColor? {
        switch self {
        case .system: nil
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .pink: .systemPink
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .gray: .systemGray
        }
    }
}

/// 配色に合わせて文字の色を変えるセル
@MainActor
protocol ThemedCell: NSTableCellView {
    var appearanceConfiguration: AppearanceConfiguration { get set }
}

extension ThemedCell {
    /// 記号に色を付ける。macOSは選択中の行の記号を白くするので、そこでは画像そのものに色を付ける。
    func tint(_ view: NSImageView, _ color: NSColor) {
        view.contentTintColor = color
        view.symbolConfiguration = isOnSelection ? .init(hierarchicalColor: color) : nil
    }

    /// ロゴの色。選択中の行では、文字の明るさに合わせて黒か白にする。
    var logoColor: NSColor {
        guard backgroundStyle == .emphasized else { return .logo }
        return HexColor(appearanceConfiguration.selectionText).isDark ? .black : .white
    }

    /// 選択中の行では、その背景に合う色を使う。
    /// macOSの標準の色は選択に合わせて自動で変わるので、色が決まっている配色だけを扱う。
    private var isOnSelection: Bool { appearanceConfiguration.palette != nil && backgroundStyle == .emphasized }
    var textColor: NSColor { isOnSelection ? appearanceConfiguration.selectionText : appearanceConfiguration.text }
    var secondaryTextColor: NSColor {
        isOnSelection ? appearanceConfiguration.selectionText.withAlphaComponent(0.8) : appearanceConfiguration.secondaryText
    }
    var attentionColor: NSColor { isOnSelection ? appearanceConfiguration.selectionText : appearanceConfiguration.attention }
}

/// 選択中の背景に、設定した色を使う行。
///
/// サイドバーの一覧では、選択中の背景をmacOSが専用のビューで描き、`drawSelection` は呼ばれない。
/// そのため、そのビューと文字の間に、色を塗ったビューを挟む。
final class AccentRowView: NSTableRowView {
    var accent: NSColor? { didSet { updateHighlight() } }
    override var isSelected: Bool { didSet { updateHighlight() } }
    override var isEmphasized: Bool { didSet { updateHighlight() } }
    let highlight = NSBox()

    init(accent: NSColor?) {
        self.accent = accent
        super.init(frame: .zero)
        highlight.boxType = .custom
        highlight.borderWidth = 0
        highlight.cornerRadius = 8
        highlight.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    private func updateHighlight() {
        // 操作していない一覧の選択は、macOSと同じ灰色のままにする。
        highlight.isHidden = !(isSelected && isEmphasized && accent != nil)
        if let accent { highlight.fillColor = accent }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        highlight.frame = bounds.insetBy(dx: 10, dy: 0)
        guard !highlight.isHidden else { return }
        let background = subviews.last { $0 is NSVisualEffectView }
        if let background { highlight.frame = background.frame }
        let position = background.flatMap(subviews.firstIndex).map { $0 + 1 } ?? 0
        guard subviews.firstIndex(of: highlight) != position else { return }
        addSubview(highlight, positioned: background == nil ? .below : .above, relativeTo: background)
    }

    /// 一覧の行を、いまの設定で描き直す。
    static func apply(_ appearance: AppearanceConfiguration, to table: NSTableView) {
        table.enumerateAvailableRowViews { row, _ in
            (row as? AccentRowView)?.accent = appearance.selection
            for case let cell as any ThemedCell in row.subviews { cell.appearanceConfiguration = appearance }
        }
    }
}
