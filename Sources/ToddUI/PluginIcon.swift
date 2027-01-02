import AppKit
import SwiftUI
import ToddCore

/// プラグインの画像か、SF Symbolsの記号
struct PluginIcon: View {
    let plugin: Plugin

    var body: some View {
        if let logo = Self.logo(of: plugin) {
            Image(nsImage: logo).foregroundStyle(Color(nsColor: .logo))
        } else {
            Image(systemName: plugin.manifest.icon)
        }
    }

    private static var logos: [URL: NSImage] = [:]

    /// プラグインが入れ替わったら、画像も読み直す。
    static func forget() { logos = [:] }

    /// 画像がないか、読み取れなければ `nil`
    static func logo(of plugin: Plugin) -> NSImage? {
        guard let url = plugin.iconImage else { return nil }
        if let logo = logos[url] { return logo }
        guard let logo = NSImage(contentsOf: url), logo.isValid, logo.size.width > 0, logo.size.height > 0 else { return nil }
        let scale = 16 / max(logo.size.width, logo.size.height)
        logo.size = NSSize(width: logo.size.width * scale, height: logo.size.height * scale)
        logo.isTemplate = true
        logo.accessibilityDescription = plugin.name
        logos[url] = logo
        return logo
    }
}

/// ボタンの名前と記号。記号は、ボタンの指定、プラグインの画像、プラグインの記号の順に使う。
struct PluginActionLabel: View {
    let plugin: Plugin
    let action: PluginManifest.Action

    var body: some View {
        if action.icon == nil, let logo = PluginIcon.logo(of: plugin) {
            Label { Text(action.label) } icon: { Image(nsImage: logo) }
        } else {
            Label(action.label, systemImage: action.icon ?? plugin.manifest.icon)
        }
    }
}

extension NSImage {
    /// 1色の画像を、指定した色で塗ったもの
    func filled(with color: NSColor) -> NSImage {
        let image = NSImage(size: size, flipped: false) { [self] rect in
            draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}

extension NSColor {
    /// ロゴの色。ロゴの多くは着色を禁じているので、配色の色は使わず、背景の明るさに合わせて黒か白にする。
    static let logo = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white : .black }
}
