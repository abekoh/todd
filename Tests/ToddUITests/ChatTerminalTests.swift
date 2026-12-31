import AppKit
import GhosttyKit
import Testing
@testable import ToddCore
@testable import ToddUI

extension ChatTerminalView {
    func screenText() -> String? {
        guard let surface else { return nil }
        var text = ghostty_text_s()
        let area = ghostty_selection_s(
            top_left: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false
        )
        guard ghostty_surface_read_text(surface, area, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }
}

@MainActor
struct ChatTerminalTests {
    @Test func rejectsTerminalClipboardRequests() {
        let callbacks = GhosttyRuntime.callbacks()
        let before = NSPasteboard.general.changeCount
        let result = callbacks.read_clipboard_cb?(nil, GHOSTTY_CLIPBOARD_STANDARD, nil, nil, 0, false)
        #expect(result == GHOSTTY_CLIPBOARD_READ_UNAVAILABLE)
        callbacks.write_clipboard_cb?(nil, GHOSTTY_CLIPBOARD_STANDARD, nil, 0, false)
        #expect(NSPasteboard.general.changeCount == before)
    }

    @Test func overridesUserConfig() throws {
        let user = """
        command = unwanted
        initial-command = unwanted
        theme = unwanted
        clipboard-read = allow
        clipboard-write = allow
        palette = 0=#123456
        background = #123456
        keybind = super+n=new_window
        keybind = shift+enter=text:\\n
        font-size = 15
        """
        let result = GhosttyConfiguration.settings(user: user, appearance: .init())
        for value in ["unwanted", "allow", "#123456", "new_window"] { #expect(!result.contains(value)) }
        for value in ["clipboard-read = deny", "clipboard-write = deny", "shift+enter=text:\\n", "font-size = 15"] {
            #expect(result.contains(value))
        }
        _ = GhosttyRuntime.shared
        let config = try #require(GhosttyConfiguration.make(.init(), user: user))
        defer { ghostty_config_free(config) }
        for index in 0..<ghostty_config_diagnostics_count(config) {
            Issue.record(Comment(rawValue: String(cString: ghostty_config_get_diagnostic(config, index).message)))
        }
    }

    @Test func palettes() {
        let latte = GhosttyConfiguration.palette(.latte, dark: false)
        for (theme, red) in [(AppearanceConfiguration.Theme.latte, "d20f39"), (.frappe, "e78284"), (.macchiato, "ed8796"), (.mocha, "f38ba8")] {
            let colors = GhosttyConfiguration.palette(theme, dark: true)
            #expect(colors.count == 16)
            #expect(colors[1] == red)
        }
        for theme in [AppearanceConfiguration.Theme.standard, .sepia, .ocean, .forest, .custom] {
            #expect(GhosttyConfiguration.palette(theme, dark: false) == latte)
            #expect(GhosttyConfiguration.palette(theme, dark: true).isEmpty)
        }
    }

    @Test func routesLinksAndTracksSize() async throws {
        var urls: [URL] = []
        var sizes: [TerminalSize] = []
        let terminal = ChatTerminal(
            executable: "/bin/cat", arguments: [], environment: [:], folder: FileManager.default.temporaryDirectory,
            openLink: { urls.append($0) }, reference: { _ in nil }, typed: {}, resized: { sizes.append($0) }, ended: {}
        )
        defer { terminal.close() }
        let surface = try #require(terminal.view.surface)
        let before = try #require(sizes.last)
        terminal.view.setFrameSize(NSSize(width: 400, height: 160))
        let after = try #require(sizes.last)
        #expect(after.cols < before.cols && after.rows < before.rows)
        let callback = try #require(GhosttyRuntime.callbacks().action_cb)
        var target = ghostty_target_s()
        target.tag = GHOSTTY_TARGET_SURFACE
        target.target.surface = surface
        let link = "file:///tmp/test"
        let handled = link.withCString { bytes in
            var action = ghostty_action_s()
            action.tag = GHOSTTY_ACTION_OPEN_URL
            action.action.open_url.url = bytes
            action.action.open_url.len = UInt(link.utf8.count)
            return callback(GhosttyRuntime.shared.app, target, action)
        }
        #expect(handled)
        #expect(await eventually { urls.first?.absoluteString == link })
        #expect(!ExternalLink.isAllowed(try #require(urls.first)))
    }

    @Test func immediateExit() async {
        var count = 0
        let terminal = ChatTerminal(
            executable: "/usr/bin/false", arguments: [], environment: [:], folder: FileManager.default.temporaryDirectory,
            openLink: { _ in }, reference: { _ in nil }, typed: {}, resized: { _ in }, ended: { count += 1 }
        )
        defer { terminal.close() }
        #expect(await eventually { count == 1 })
    }

    @Test func shiftEnterUsesConfiguredBinding() async throws {
        let terminal = ChatTerminal(
            executable: "/bin/cat", arguments: [], environment: [:], folder: FileManager.default.temporaryDirectory,
            openLink: { _ in }, reference: { _ in nil }, typed: {}, resized: { _ in }, ended: {}
        )
        defer { terminal.close() }
        let surface = try #require(terminal.view.surface)
        let config = try #require(GhosttyConfiguration.make(.init(), user: "keybind = shift+enter=text:SHIFT_ENTER"))
        defer { ghostty_config_free(config) }
        ghostty_surface_update_config(surface, config)
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        terminal.view.keyDown(with: event)
        #expect(await eventually { terminal.view.screenText()?.contains("SHIFT_ENTER") == true })
    }

    @Test func backspaceAndTyping() async throws {
        var typed = 0
        let terminal = ChatTerminal(
            executable: "/bin/sh", arguments: ["-c", "printf 'READY\\033[6n'; exec /bin/cat"],
            environment: [:], folder: FileManager.default.temporaryDirectory,
            openLink: { _ in }, reference: { _ in nil }, typed: { typed += 1 }, resized: { _ in }, ended: { Issue.record("closed") }
        )
        defer { terminal.close() }
        let view = terminal.view
        #expect(await eventually { view.screenText()?.contains("READY") == true })
        #expect(typed == 0)
        for (code, text) in [(0, "a"), (11, "b"), (51, "\u{7f}"), (8, "c")] {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code)
            ))
            view.keyDown(with: event)
        }
        #expect(await eventually { view.screenText()?.contains("ac") == true })
        #expect(typed == 4)
    }
}
