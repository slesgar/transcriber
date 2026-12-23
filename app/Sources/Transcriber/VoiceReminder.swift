import Foundation
import UserNotifications

/// The notification carries no session identity. Only the current invitation can open a review.
final class VoiceReminder: NSObject, UNUserNotificationCenterDelegate {
    enum Intent { case open, mute, ignore }
    static let category = UNNotificationCategory(identifier: "voice-review", actions: [
        UNNotificationAction(identifier: "open-review", title: "Проверить", options: [.foreground]),
        UNNotificationAction(identifier: "mute-review", title: "Больше не показывать", options: [])
    ], intentIdentifiers: [], options: [])

    static func intent(_ action: String) -> Intent {
        switch action {
        case UNNotificationDefaultActionIdentifier, "open-review": return .open
        case "mute-review": return .mute
        default: return .ignore
        }
    }

    static func request() -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category.identifier
        content.title = "Проверить голоса?"
        content.body = "Послушай короткие фрагменты и уточни, кто говорил."
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }

    private var center: UNUserNotificationCenter?
    private var active: String?
    var onMute: (() -> Void)?
    private var open: (() -> Void)?

    func install() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        self.center = center
        center.delegate = self
        center.setNotificationCategories([Self.category])
        center.getDeliveredNotifications { notifications in
            let old = notifications.filter { $0.request.content.categoryIdentifier == Self.category.identifier }
            center.removeDeliveredNotifications(withIdentifiers: old.map { $0.request.identifier })
        }
    }

    func cancel() {
        if let active {
            center?.removePendingNotificationRequests(withIdentifiers: [active])
            center?.removeDeliveredNotifications(withIdentifiers: [active])
        }
        active = nil
        open = nil
    }

    func post(open: @escaping () -> Void) {
        cancel()
        guard let center else { return }
        let request = Self.request()
        active = request.identifier
        self.open = open
        // Provisional delivery never asks for attention with a permissions dialog.
        Task { @MainActor [weak self] in
            let settings = await center.notificationSettings()
            guard self?.active == request.identifier else { return }
            switch settings.authorizationStatus {
            case .authorized, .provisional: break
            case .notDetermined:
                guard (try? await center.requestAuthorization(options: [.alert, .provisional])) == true,
                      self?.active == request.identifier else { return }
            default: return
            }
            try? await center.add(request)
            if self?.active != request.identifier {
                center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async {
            completion(self.active == notification.request.identifier ? [.banner, .list] : [])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        DispatchQueue.main.async {
            defer { completion() }
            guard response.notification.request.content.categoryIdentifier == Self.category.identifier else { return }
            switch Self.intent(response.actionIdentifier) {
            case .open:
                if self.active == response.notification.request.identifier { self.open?() }
            case .mute: self.onMute?()
            case .ignore: break
            }
        }
    }
}
