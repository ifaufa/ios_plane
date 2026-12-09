import Foundation
import UserNotifications
import UIKit

/// 追更通知与角标
enum FollowNotifier {
    static func ensureAuthorization() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, error in
                if let error {
                    DiagnosticsLog.write("[追更] 通知授权失败：" + error.localizedDescription)
                }
            }
        }
    }

    static func notifyNewEpisode(series: String, episode: Int, itemID: UUID) {
        ensureAuthorization()
        let content = UNMutableNotificationContent()
        content.title = "《" + series + "》更新"
        content.body = "已更新到 第 " + String(episode) + " 集，点击查看"
        content.sound = .default
        content.userInfo = ["followID": itemID.uuidString]
        let request = UNNotificationRequest(identifier: "follow-" + itemID.uuidString + "-" + String(episode),
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                DiagnosticsLog.write("[追更] 通知发送失败：" + error.localizedDescription)
            }
        }
    }

    static func updateBadge(unreadCount: Int) {
        Task { @MainActor in
            UIApplication.shared.applicationIconBadgeNumber = max(0, unreadCount)
            UNUserNotificationCenter.current().setBadgeCount(max(0, unreadCount)) { _ in }
        }
    }
}
