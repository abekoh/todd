import AppKit
import GhosttyKit
import ToddCore

enum GhosttyConfiguration {
    // https://github.com/catppuccin/ghostty/tree/main/themes
    // 暗い背景の共通色は、paletteを指定せずGhosttyの既定値を使う。
    static func palette(_ theme: AppearanceConfiguration.Theme, dark: Bool) -> [String] {
        let colors: String
        switch theme {
        case .frappe:
            colors = "51576d e78284 a6d189 e5c890 8caaee f4b8e4 81c8be a5adce 626880 e67172 8ec772 d9ba73 7b9ef0 f2a4db 5abfb5 b5bfe2"
        case .macchiato:
            colors = "494d64 ed8796 a6da95 eed49f 8aadf4 f5bde6 8bd5ca a5adcb 5b6078 ec7486 8ccf7f e1c682 78a1f6 f2a9dd 63cbc0 b8c0e0"
        case .mocha:
            colors = "45475a f38ba8 a6e3a1 f9e2af 89b4fa f5c2e7 94e2d5 a6adc8 585b70 f37799 89d88b ebd391 74a8fc f2aede 6bd7ca bac2de"
        default:
            if dark && theme != .latte { return [] }
            colors = "5c5f77 d20f39 40a02b df8e1d 1e66f5 ea76cb 179299 acb0be 6c6f85 de293e 49af3d eea02d 456eff fe85d8 2d9fa8 bcc0cc"
        }
        return colors.split(separator: " ").map(String.init)
    }

    static func settings(user: String, appearance: AppearanceConfiguration) -> String {
        // 端末の表示・入力に関する設定だけを継承する。起動コマンドはsurfaceごとに指定する。
        var lines = ["keybind = clear"]
        for line in user.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "keybind":
                guard let action = value.split(separator: "=", maxSplits: 1).last,
                      ["text:", "esc:", "csi:", "scroll_", "increase_font_size:", "decrease_font_size:", "reset_font_size"]
                        .contains(where: { action.hasPrefix($0) }) else { continue }
            case "macos-option-as-alt", "scrollback-limit", "mouse-scroll-multiplier", "mouse-hide-while-typing",
                 "cursor-style", "cursor-style-blink", "window-padding-x", "window-padding-y", "window-padding-balance",
                 "adjust-cell-width", "adjust-cell-height", "grapheme-width-method", "bold-is-bright":
                break
            default:
                guard key.hasPrefix("font-") else { continue }
            }
            lines.append("\(key) = \(value)")
        }
        let background = HexColor(appearance.background)
        let foreground = HexColor(appearance.palette == nil ? .textColor : appearance.text)
        lines += [
            "clipboard-read = deny", "clipboard-write = deny", "copy-on-select = false",
            "link-url = true", "background = \(background.text)", "foreground = \(foreground.text)",
            "keybind = super+equal=increase_font_size:1", "keybind = super+minus=decrease_font_size:1",
            "keybind = super+zero=reset_font_size", "keybind = super+home=scroll_to_top",
            "keybind = super+end=scroll_to_bottom", "keybind = shift+page_up=scroll_page_up",
            "keybind = shift+page_down=scroll_page_down",
        ]
        for (index, color) in palette(appearance.theme, dark: background.isDark).enumerated() {
            lines.append("palette = \(index)=#\(color)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func make(_ appearance: AppearanceConfiguration, user: String? = nil) -> ghostty_config_t? {
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/ghostty/config")
        let user = user ?? (try? String(contentsOf: path, encoding: .utf8)) ?? ""
        // ghostty.hは設定をファイルから読み込む。読み込み後は残さない。
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try settings(user: user, appearance: appearance).write(to: file, atomically: true, encoding: .utf8)
        } catch { return nil }
        guard let config = ghostty_config_new() else { return nil }
        ghostty_config_load_file(config, file.path)
        ghostty_config_finalize(config)
        return config
    }
}
