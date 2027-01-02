import AppKit
import ToddCore
import UserNotifications

/// チャットのAIが止まったことの知らせ
struct ChatAlert: Equatable {
    /// タブのID
    let id: String
    let kind: ChatTab.Kind
    let task: String?
    let agent: ChatAgent
    let attention: Attention

    init(_ tab: ChatTab, _ attention: Attention) {
        (id, kind, task, agent, self.attention) = (tab.id, tab.kind, tab.task, tab.agent, attention)
    }

    var message: String {
        let purpose = switch kind {
        case .grill: "Grill: "
        case .draft: "作成: "
        case .plugin: "プラグイン: "
        case .resident, .manual, .work: ""
        }
        let event = switch attention {
        case .blocked: "\(agent.name)が回答か許可を待っています"
        case .finished: "\(agent.name)が応答を終えました"
        case .failed: "\(agent.name)がエラーで止まりました"
        }
        return purpose + event
    }
}

/// macOSの通知を出し、クリックを受け取る。
@MainActor
final class ChatNotifications: NSObject, UNUserNotificationCenterDelegate {
    /// クリックされた通知の、タブとタスクのID
    var open: (_ id: String, _ task: String?) -> Void = { _, _ in }
    /// アプリとして起動していなければ、通知の仕組みを使えない。
    private let center: UNUserNotificationCenter? = Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil

    /// クリックで起動されたときも受け取れるように、アプリの起動中に呼ぶ。
    func start() {
        center?.delegate = self
        Task { _ = try? await center?.requestAuthorization(options: [.alert, .sound]) }
    }

    func post(_ alert: ChatAlert, title: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = alert.message
        content.sound = .default
        content.threadIdentifier = alert.task ?? alert.id
        content.userInfo = ["id": alert.id, "task": alert.task ?? ""]
        // 同じAIの古い知らせは、新しいもので置き換える。
        center.add(UNNotificationRequest(identifier: alert.id, content: content, trigger: nil))
    }

    /// TODDが前面にあっても、ほかのタブのことは画面では気付きにくいので知らせる。
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let information = response.notification.request.content.userInfo
        guard let id = information["id"] as? String else { return }
        let task = (information["task"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        await MainActor.run { open(id, task) }
    }

    /// オーナーが通知を止めているか
    func isDenied() async -> Bool {
        guard let center else { return false }
        return await center.notificationSettings().authorizationStatus == .denied
    }
}
