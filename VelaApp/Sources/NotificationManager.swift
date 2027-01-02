import Foundation
import UserNotifications

/// Manages native iOS user notifications and tap-to-open thread deep links.
@MainActor
public final class NotificationManager: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    public var onOpenThread: ((UUID, String) -> Void)?

    static let taskBadgeKey = "vela.showOpenTaskBadge"
    enum BadgePermission { case undecided, enabled, disabled }
    @Published private(set) var badgePermission: BadgePermission?
    private(set) var taskBadgeCount = 0
    private var active = false

    func updateTaskBadge(openCount: Int, enabled: Bool) {
        taskBadgeCount = enabled ? openCount : 0
        refreshTaskBadge()
    }

    private func refreshTaskBadge() {
        guard active else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                badgePermission = .undecided
                return
            }
            guard settings.authorizationStatus != .denied, settings.badgeSetting == .enabled else {
                badgePermission = .disabled
                return
            }
            badgePermission = .enabled
            // Read the latest count after the permission check, including any workspace switch.
            try? await center.setBadgeCount(taskBadgeCount)
        }
    }

    public func activate() {
        guard !active else { return }
        active = true
        UNUserNotificationCenter.current().delegate = self
    }

    func clearLocalNotifications() {
        guard active else { return }
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    public func requestAuthorization() async -> Bool {
        guard active else { return false }
        defer { refreshTaskBadge() }
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    public func postAssistantUpdate(serverID: UUID, threadId: String, title: String, body: String) {
        guard active else { return }
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "Vela" : title
        content.body = body
        content.sound = .default
        content.userInfo = ["threadId": threadId, "serverID": serverID.uuidString]

        let request = UNNotificationRequest(
            identifier: "vela.thread.\(threadId).\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // The async delegate bridge can finish on a background executor. UIKit
    // updates the scene snapshot from the response completion on iOS 27.
    // Use the callback forms so the final handoff always runs on MainActor.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completion: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        let ordinary = notification.request.content.userInfo["threadId"] is String
        Task { @MainActor in
            completion(ordinary ? [.banner, .sound, .list] : [])
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completion: @escaping @Sendable () -> Void
    ) {
        handleResponse(to: response.notification.request, action: response.actionIdentifier, completion: completion)
    }

    nonisolated func handleResponse(to request: UNNotificationRequest, action: String,
                                    completion: @escaping @Sendable () -> Void) {
        let info = request.content.userInfo
        let threadId = info["threadId"] as? String
        let serverID = (info["serverID"] as? String).flatMap(UUID.init(uuidString:))
        Task { @MainActor in
            defer { completion() }
            guard action == UNNotificationDefaultActionIdentifier else { return }
            if let serverID, let threadId, !threadId.isEmpty {
                onOpenThread?(serverID, threadId)
            }
        }
    }
}
