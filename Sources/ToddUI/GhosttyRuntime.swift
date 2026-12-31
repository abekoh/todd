// Adapted from Ghostty.App.swift (Ghostty v1.4.0).
// Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors. MIT, see Resources/Ghostty-LICENSE.
import AppKit
import GhosttyKit

@MainActor
final class GhosttyRuntime: NSObject {
    static let shared = GhosttyRuntime()
    private(set) var app: ghostty_app_t?
    private var nextID = 0
    private let views = NSMapTable<NSNumber, ChatTerminalView>.strongToWeakObjects()

    private override init() {
        super.init()
        guard ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == GHOSTTY_SUCCESS,
              let config = GhosttyConfiguration.make(.init()) else { return }
        defer { ghostty_config_free(config) }
        var runtime = Self.callbacks()
        guard let app = ghostty_app_new(&runtime, config) else { return }
        self.app = app
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(self, selector: #selector(updateFocus), name: name, object: nil)
        }
        updateFocus()
    }

    @objc private func updateFocus() {
        if let app { ghostty_app_set_focus(app, NSApp?.isActive == true) }
    }

    func register(_ view: ChatTerminalView) -> Int {
        nextID += 1
        views.setObject(view, forKey: NSNumber(value: nextID))
        return nextID
    }

    func unregister(_ id: Int) { views.removeObject(forKey: NSNumber(value: id)) }

    // 描画スレッドからも呼ばれる。解放済みのsurfaceに触れないよう、IDと値だけを渡す。
    nonisolated static func callbacks() -> ghostty_runtime_config_s {
        ghostty_runtime_config_s(
            userdata: nil, supports_selection_clipboard: false,
            wakeup_cb: { _ in
                DispatchQueue.main.async {
                    if let app = GhosttyRuntime.shared.app { ghostty_app_tick(app) }
                }
            },
            action_cb: { _, target, action in
                let isURL = action.tag == GHOSTTY_ACTION_OPEN_URL
                guard target.tag == GHOSTTY_TARGET_SURFACE, let surface = target.target.surface else { return isURL }
                let id = Int(bitPattern: ghostty_surface_userdata(surface))
                switch action.tag {
                case GHOSTTY_ACTION_OPEN_URL:
                    // falseを返すとGhosttyが直接開くため、不正なURLも処理済みにする。
                    let value = action.action.open_url
                    if let bytes = value.url {
                        let string = String(decoding: UnsafeRawBufferPointer(start: bytes, count: Int(value.len)), as: UTF8.self)
                        GhosttyRuntime.deliver(id) { view in
                            if let url = URL(string: string) { view.openLink(url) }
                        }
                    }
                case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
                    GhosttyRuntime.deliver(id) { $0.didEnd() }
                case GHOSTTY_ACTION_CELL_SIZE:
                    GhosttyRuntime.deliver(id) { $0.reportSize() }
                default: return false
                }
                return true
            },
            read_clipboard_cb: { _, _, _, _, _, _ in GHOSTTY_CLIPBOARD_READ_UNAVAILABLE },
            confirm_read_clipboard_cb: { userdata, request, state, kind in
                let id = Int(bitPattern: userdata)
                let token = Int(bitPattern: state)
                var paste: String?
                if kind == GHOSTTY_CLIPBOARD_REQUEST_PASTE, let data = request?.pointee,
                   data.contents_len == 1, let item = data.contents?.pointee, let bytes = item.data {
                    paste = String(decoding: UnsafeRawBufferPointer(start: bytes, count: item.len), as: UTF8.self)
                }
                GhosttyRuntime.deliver(id) { [paste] view in
                    guard let surface = view.surface else { return }
                    ghostty_surface_deny_clipboard_request(surface, UnsafeMutableRawPointer(bitPattern: token))
                    if let paste { view.confirmPaste(paste) }
                }
            },
            write_clipboard_cb: { _, _, _, _, _ in },
            close_surface_cb: { userdata, _ in GhosttyRuntime.deliver(Int(bitPattern: userdata)) { $0.didEnd() } }
        )
    }

    nonisolated private static func deliver(_ id: Int, _ body: @escaping @MainActor @Sendable (ChatTerminalView) -> Void) {
        DispatchQueue.main.async {
            if let view = shared.views.object(forKey: NSNumber(value: id)) { body(view) }
        }
    }
}
