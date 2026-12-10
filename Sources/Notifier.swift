import UserNotifications

/// 自動の切り替えを通知センターで知らせる。許可されていないときは、何もせずに終わる。
enum Notifier {
    private static let title = "LidAwake"

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    static func post(_ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    /// 通知センターに残っている、このアプリの通知の本文を返す (動作確認用)。
    static func deliveredBodies(_ completion: @escaping @Sendable ([String]) -> Void) {
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            completion(notifications.map(\.request.content.body))
        }
    }

    static func describeAuthorization(_ completion: @escaping @Sendable (String) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional: completion("authorized")
            case .denied: completion("denied")
            case .notDetermined: completion("notDetermined")
            default: completion("other")
            }
        }
    }
}
