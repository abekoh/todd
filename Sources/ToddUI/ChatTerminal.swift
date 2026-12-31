// Adapted from Ghostty v1.4.0 SurfaceView.swift and SurfaceView_AppKit.swift.
// Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors. MIT, see Resources/Ghostty-LICENSE.
import AppKit
import GhosttyKit
import ToddCore

@MainActor
final class ChatTerminal {
    let view = ChatTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 320))

    init(
        executable: String, arguments: [String], environment: [String: String], folder: URL,
        openLink: @escaping (URL) -> Void, reference: @escaping (String) -> String?, typed: @escaping () -> Void,
        resized: @escaping (TerminalSize) -> Void, ended: @escaping () -> Void
    ) {
        view.openLink = openLink
        view.reference = reference
        view.typed = typed
        view.resized = resized
        view.ended = ended
        view.start(command: Self.command([executable] + arguments), environment: environment, folder: folder)
    }

    // Ghosttyがシェルに渡すコマンドでは、引数を一つずつ引用する。
    static func command(_ arguments: [String]) -> String {
        arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    /// hc attachだけを終了する。AIはhcで動き続ける。
    func close() {
        view.close()
        view.removeFromSuperview()
    }

    isolated deinit { view.close() }
}

final class ChatTerminalView: NSView {
    private(set) var surface: ghostty_surface_t?
    private var id: Int?
    var openLink: (URL) -> Void = { _ in }
    fileprivate var reference: (String) -> String? = { _ in nil }
    var typed: () -> Void = {}
    fileprivate var resized: (TerminalSize) -> Void = { _ in }
    fileprivate var ended: (() -> Void)?
    var appearanceConfiguration = AppearanceConfiguration() {
        didSet { if appearanceConfiguration != oldValue { applyColors() } }
    }
    var marked = ""
    var committed: String?
    private var tracking: NSTrackingArea?

    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.toddTimeline])
        setAccessibilityLabel("チャット")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    fileprivate func start(command: String, environment: [String: String], folder: URL) {
        let runtime = GhosttyRuntime.shared
        if let app = runtime.app {
            let id = runtime.register(self)
            self.id = id
            var config = ghostty_surface_config_new()
            config.userdata = UnsafeMutableRawPointer(bitPattern: id)
            config.platform_tag = GHOSTTY_PLATFORM_MACOS
            config.platform.macos.nsview = Unmanaged.passUnretained(self).toOpaque()
            config.scale_factor = scale
            var variables = environment.map { ghostty_env_var_s(key: UnsafePointer(strdup($0.key)), value: UnsafePointer(strdup($0.value))) }
            defer {
                for variable in variables {
                    free(UnsafeMutablePointer(mutating: variable.key))
                    free(UnsafeMutablePointer(mutating: variable.value))
                }
            }
            surface = variables.withUnsafeMutableBufferPointer { buffer in
                config.env_vars = buffer.baseAddress
                config.env_var_count = buffer.count
                return command.withCString { cmd in
                    folder.path.withCString { dir in
                        config.command = cmd
                        config.working_directory = dir
                        return ghostty_surface_new(app, &config)
                    }
                }
            }
        }
        guard surface != nil else {
            DispatchQueue.main.async { [weak self] in self?.didEnd() }
            return
        }
        resize()
        applyColors()
    }

    fileprivate func close() {
        ended = nil
        if let id { GhosttyRuntime.shared.unregister(id) }
        id = nil
        if let surface {
            self.surface = nil
            ghostty_surface_free(surface)
        }
    }

    func didEnd() {
        let notify = ended
        ended = nil
        notify?()
    }

    private var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1 }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resize()
    }

    override func viewDidChangeBackingProperties() { resize() }

    override func viewDidMoveToWindow() {
        guard let surface else { return }
        ghostty_surface_set_occlusion(surface, window != nil)
        if let window {
            resize()
            ghostty_surface_refresh(surface)
            window.makeFirstResponder(self)
        }
    }

    private func resize() {
        guard let surface, bounds.width > 0, bounds.height > 0 else { return }
        ghostty_surface_set_content_scale(surface, scale, scale)
        ghostty_surface_set_size(surface, UInt32(bounds.width * scale), UInt32(bounds.height * scale))
        reportSize()
    }

    func reportSize() {
        guard let surface else { return }
        let size = ghostty_surface_size(surface)
        if size.columns > 0 && size.rows > 0 { resized(TerminalSize(cols: Int(size.columns), rows: Int(size.rows))) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        guard let surface else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let config = GhosttyConfiguration.make(appearanceConfiguration) else { return }
            defer { ghostty_config_free(config) }
            ghostty_surface_update_config(surface, config)
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.string(forType: .toddTimeline) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let surface, let id = sender.draggingPasteboard.string(forType: .toddTimeline),
              let text = reference(id) else { return false }
        let input = text + " "
        ghostty_surface_text(surface, input, UInt(input.utf8.count))
        window?.makeFirstResponder(self)
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self)
        tracking = area
        addTrackingArea(area)
    }
}
