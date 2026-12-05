import AppKit
import UserNotifications
import DeckPresenter

/// The only code that talks to macOS's notifications (`test.sh` checks). Made only when `NoticeGate` says
/// `.system`. Text is the notice's names only, with no sound.
@MainActor
final class SystemNotifier: NSObject, Notifier, UNUserNotificationCenterDelegate {
    /// Whether a Ornetic window is in front: a notification isn't shown at all then.
    var windowInFront: () -> Bool = { false }
    /// A click: the keys the notification was about, and whether it was for a fix that didn't finish.
    var clicked: (_ keys: [String], _ failed: Bool) -> Void = { _, _ in }

    /// Called before launch finishes, so a click that launched the app isn't lost.
    func install() { UNUserNotificationCenter.current().delegate = self }

    func post(_ n: MenuNotice, id: String, failed: Bool) {
        let c = UNMutableNotificationContent()
        c.title = n.title
        c.body = n.body
        c.userInfo = ["keys": n.keys, "failed": failed]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { _ in }
    }

    func remove(_ ids: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    func askIfNeeded() {
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert])
        }
    }

    func openSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    func permission() async -> NoticePermission {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await MainActor.run { self.windowInFront() } ? [] : [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let info = response.notification.request.content.userInfo
        let keys = info["keys"] as? [String] ?? []
        let failed = info["failed"] as? Bool ?? false
        await MainActor.run { self.clicked(keys, failed) }
    }
}
