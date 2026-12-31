import Foundation
import Testing
@testable import ToddCore

@Suite struct ThemePaletteTests {
    /// https://github.com/catppuccin/slack にある文字列
    private let mocha = "#1E1E2E,#F8F8FA,#CBA6F7,#1E1E2E,#11111B,#CDD6F4,#CBA6F7,#EBA0AC,#1E1E2E,#CDD6F4"

    @Test func readsSlackThemes() throws {
        let palette = try ThemePalette(parsing: mocha)
        #expect(palette.text == "#1E1E2E,#1E1E2E,#CDD6F4,#CBA6F7,#1E1E2E,#EBA0AC")
        #expect(try ThemePalette(parsing: palette.text) == palette)
        // 古い8色の文字列と、READMEから余分な記号ごと写した文字列も読む。
        #expect(try ThemePalette(parsing: mocha.split(separator: ",").prefix(8).joined(separator: ",")) == palette)
        #expect(try ThemePalette(parsing: "```\n  \(mocha.lowercased().replacing(",", with: ", "))\n```\n") == palette)
        for text in ["", "#1E1E2E", "\(mocha),#000000", mocha.replacing("#CBA6F7", with: "purple"), mocha.replacing("#CBA6F7", with: "#FFF")] {
            #expect(throws: ToddError.self) { try ThemePalette(parsing: text) }
        }
    }

    @Test func builtInPalettesAreLightOrDark() {
        #expect(!ThemePalette.latte[.background].isDark)
        for palette in [ThemePalette.frappe, .macchiato, .mocha] { #expect(palette[.background].isDark && !palette[.text].isDark) }
    }

    @Test func isKeptInTheSharedConfiguration() throws {
        let palette = try ThemePalette(parsing: mocha)
        var changed = Configuration(), yaml = YAMLMapping()
        changed.appearance.use(palette)
        changed.write(to: &yaml, from: Configuration())
        let read = try Configuration(YAMLMapping(parsing: yaml.serialized()))
        #expect(read.appearance == changed.appearance && read.appearance.palette == palette)
        // 手で書いた色に誤りや不足があっても、ほかの色は使う。
        let partial = try Configuration(YAMLMapping(parsing: "appearance:\n  theme: custom\n  colors:\n    background: '#000000'\n    text: white\n"))
        #expect(partial.appearance.palette?[.background].text == "#000000")
        #expect(partial.appearance.palette?[.text] == ThemePalette.latte[.text])
    }
}
