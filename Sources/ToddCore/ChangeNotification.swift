import Foundation

/// ファイルの監視では分からない変更を、ほかのプロセスに知らせる。内容は含めず、受け手が読み直す。
public enum ChangeNotification {
    public static let name = "dev.todd.state-changed"

    static func post() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true
        )
    }
}
