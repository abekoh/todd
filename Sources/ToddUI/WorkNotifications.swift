import AppKit
import ToddCore
import UserNotifications

/// 作業のAIが止まったことの知らせ
struct WorkAlert: Equatable {
    /// タブか、オーナーが開いたAIの会話のID
    let id: String
    let task: String?
    let repository: String?
    let agent: ChatAgent
    let attention: Attention

    init(_ tab: ChatTab, _ attention: Attention) {
        (id, task, repository, agent, self.attention) = (tab.id, tab.task, tab.repository, tab.agent, attention)
    }

    init(_ session: AgentSession, _ attention: Attention) {
        (id, task, repository, agent, self.attention) = (session.id, session.task, session.repository, session.agent, attention)
    }

    var message: String {
        let place = repository.map { " (\(TaskWorkspace.label(of: $0)))" } ?? ""
        return switch attention {
        case .blocked: "\(agent.name)が許可か回答を待っています\(place)"
        case .finished: "\(agent.name)が応答を終えました\(place)"
        case .failed: "\(agent.name)がエラーで止まりました\(place)"
        }
    }
}

/// macOSの通知を出し、クリックを受け取る。
@MainActor
final class WorkNotifications: NSObject, UNUserNotificationCenterDelegate {
    /// クリックされた通知の、AIとタスクのID
    var open: (_ id: String, _ task: String?) -> Void = { _, _ in }
    /// アプリとして起動していなければ、通知の仕組みを使えない。
    private let center: UNUserNotificationCenter? = Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil

    /// クリックで起動されたときも受け取れるように、アプリの起動中に呼ぶ。
    func start() {
        center?.delegate = self
        Task { _ = try? await center?.requestAuthorization(options: [.alert, .sound]) }
    }

    func post(_ alert: WorkAlert, title: String) {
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

    /// TODDを見ていても、作業は画面に出ていないので知らせる。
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
