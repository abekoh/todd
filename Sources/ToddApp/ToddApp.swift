import AppKit
import SwiftUI
import ToddUI

@main
struct ToddApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("TODD", id: "main") {
            Group {
                if let model = delegate.model {
                    MainView(model: model)
                } else {
                    ContentUnavailableView(
                        "TODDを開始できません", systemImage: "exclamationmark.triangle",
                        description: Text(delegate.startupError ?? "")
                    )
                }
            }
            .frame(minWidth: 860, minHeight: 420)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1400, height: 860)
        .commands { TaskMenu(model: delegate.model) }

        Settings { if let model = delegate.model { SettingsView(model: model) } }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel?
    let startupError: String?

    override init() {
        do {
            model = try AppModel()
            startupError = nil
        } catch {
            model = nil
            startupError = "\(error)"
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        Task { await model?.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        Task {
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
