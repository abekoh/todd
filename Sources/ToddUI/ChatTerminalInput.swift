// Adapted from Ghostty v1.4.0 SurfaceView_AppKit.swift, Ghostty.Input.swift and NSEvent+Extension.swift.
// Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors. MIT, see Resources/Ghostty-LICENSE.
import AppKit
import GhosttyKit

private extension NSEvent.ModifierFlags {
    var ghostty: ghostty_input_mods_e {
        var bits = GHOSTTY_MODS_NONE.rawValue
        if contains(.shift) { bits |= GHOSTTY_MODS_SHIFT.rawValue }
        if contains(.control) { bits |= GHOSTTY_MODS_CTRL.rawValue }
        if contains(.option) { bits |= GHOSTTY_MODS_ALT.rawValue }
        if contains(.command) { bits |= GHOSTTY_MODS_SUPER.rawValue }
        if contains(.capsLock) { bits |= GHOSTTY_MODS_CAPS.rawValue }
        if rawValue & UInt(NX_DEVICERALTKEYMASK) != 0 { bits |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        return ghostty_input_mods_e(bits)
    }
}

extension ChatTerminalView: @MainActor NSTextInputClient {
    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, true) }
        return true
    }

    override func resignFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, false) }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else { return }
        let wasComposing = hasMarkedText()
        let translation = ghostty_surface_key_translation_mods(surface, event.modifierFlags.ghostty)
        var flags = event.modifierFlags
        if translation.rawValue & GHOSTTY_MODS_ALT.rawValue == 0 { flags.remove(.option) }
        let translated = flags == event.modifierFlags ? event : NSEvent.keyEvent(
            with: .keyDown, location: event.locationInWindow, modifierFlags: flags, timestamp: event.timestamp,
            windowNumber: event.windowNumber, context: nil, characters: event.characters(byApplyingModifiers: flags) ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: event.isARepeat, keyCode: event.keyCode
        ) ?? event

        committed = ""
        defer { committed = nil }
        interpretKeyEvents([translated])
        let text = committed ?? ""
        // 変換の確定に使ったEnterや取り消しのEscを端末へ重ねて送らない。
        if wasComposing || hasMarkedText() {
            if !text.isEmpty && sendCommittedText(text) { typed() }
            return
        }

        // Backspace、矢印、EnterなどはinsertTextを通らない。物理キーも渡してGhosttyに符号化させる。
        var characters = text.isEmpty ? translated.characters ?? "" : text
        if let scalar = characters.unicodeScalars.first,
           scalar.value < 32 || scalar.value == 127 || (0xf700...0xf8ff).contains(scalar.value) {
            characters = flags.contains(.control) ? event.characters(byApplyingModifiers: flags.subtracting(.control)) ?? "" : ""
        }
        if sendKey(event, text: characters, consumed: flags) && !flags.contains(.command) { typed() }
    }

    override func keyUp(with event: NSEvent) {
        if !hasMarkedText() { _ = sendKey(event, text: "", consumed: event.modifierFlags) }
    }

    // interpretKeyEventsが生成するdeleteBackward:などはkeyDownで一度だけ処理する。
    override func doCommand(by selector: Selector) {}

    // 確定文字には物理キーを関連付けない。貼り付け扱いにもさせない。
    private func sendCommittedText(_ text: String) -> Bool {
        guard let surface else { return false }
        var key = ghostty_input_key_s()
        key.action = GHOSTTY_ACTION_PRESS
        return text.withCString {
            key.text = $0
            return ghostty_surface_key(surface, key)
        }
    }

    private func sendKey(_ event: NSEvent, text: String, consumed: NSEvent.ModifierFlags) -> Bool {
        guard let surface else { return false }
        var key = ghostty_input_key_s()
        key.action = event.type == .keyUp ? GHOSTTY_ACTION_RELEASE : event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        key.keycode = UInt32(event.keyCode)
        key.mods = event.modifierFlags.ghostty
        key.consumed_mods = consumed.subtracting([.control, .command]).ghostty
        key.unshifted_codepoint = event.characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
        return text.withCString {
            key.text = text.isEmpty ? nil : $0
            return ghostty_surface_key(surface, key)
        }
    }

    private func string(_ value: Any) -> String {
        (value as? NSAttributedString)?.string ?? value as? String ?? ""
    }

    func insertText(_ value: Any, replacementRange: NSRange) {
        unmarkText()
        let text = string(value)
        if committed != nil {
            committed?.append(text)
        } else {
            _ = sendCommittedText(text)
        }
    }

    func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = string(value)
        if let surface { ghostty_surface_preedit(surface, marked, UInt(marked.utf8.count)) }
    }

    func unmarkText() {
        guard hasMarkedText() else { return }
        marked = ""
        if let surface { ghostty_surface_preedit(surface, nil, 0) }
    }

    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange { NSRange(location: marked.isEmpty ? NSNotFound : 0, length: marked.utf16.count) }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface, let window else { return .zero }
        var x = 0.0, y = 0.0, w = 0.0, h = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let rect = NSRect(x: x, y: bounds.height - y, width: w, height: h)
        return window.convertToScreen(convert(rect, to: nil))
    }

    // TODDのメニューで使うキーは奪わない。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return false }
        switch event.keyCode {
        case 8: copy(nil)
        case 9: paste(nil)
        case 0: selectAll(nil)
        case 24, 27, 29, 115, 119: keyDown(with: event)
        default: return false
        }
        return true
    }

    @objc func copy(_ sender: Any?) {
        guard let surface else { return }
        var selection = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &selection) else { return }
        defer { ghostty_surface_free_text(surface, &selection) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(cString: selection.text), forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard let surface, let text = NSPasteboard.general.string(forType: .string) else { return }
        ghostty_surface_paste_text(surface, text, UInt(text.utf8.count))
    }

    func confirmPaste(_ text: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "端末に貼り付けますか？"
        alert.informativeText = "貼り付けた内容がそのまま実行されることがあります。\n\n" + String(text.prefix(500))
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "貼り付ける")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let surface = self?.surface else { return }
            ghostty_surface_text(surface, text, UInt(text.utf8.count))
        }
    }

    override func selectAll(_ sender: Any?) {
        if let surface { _ = ghostty_surface_binding_action(surface, "select_all", 10) }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, event.modifierFlags.ghostty)
    }

    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseDown(with event: NSEvent) {
        guard let surface else { return }
        window?.makeFirstResponder(self)
        mouseMoved(with: event)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, event.modifierFlags.ghostty)
    }

    override func mouseUp(with event: NSEvent) {
        guard let surface else { return }
        mouseMoved(with: event)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, event.modifierFlags.ghostty)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        let phase: Int32 = switch event.momentumPhase {
        case .began: 1
        case .stationary: 2
        case .changed: 3
        case .ended: 4
        case .cancelled: 5
        case .mayBegin: 6
        default: 0
        }
        let precise = event.hasPreciseScrollingDeltas
        let factor: CGFloat = precise ? 2 : 1
        ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX * factor, event.scrollingDeltaY * factor,
                                     phase << 1 | (precise ? 1 : 0))
    }
}
