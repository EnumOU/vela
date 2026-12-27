import SwiftUI
import UIKit

@MainActor
final class VelaAppDelegate: NSObject, UIApplicationDelegate {
    static let notifications = NotificationManager()
    static let controller = VoiceSessionController(notificationManager: notifications)

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Self.notifications.activate()
        Self.controller.watch.wireWatchCallbacks()
        return true
    }

}

@main
struct VelaApp: App {
    @UIApplicationDelegateAdaptor(VelaAppDelegate.self) private var appDelegate
    @State private var controller = VelaAppDelegate.controller
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TimelineView(.everyMinute) { tick in
                let edition = Edition(at: tick.date)
                MainTabView(controller: controller)
                    .environment(\.edition, edition)
            }
            .environment(\.locale, Locale(identifier: controller.connection.settings.language.rawValue))
            #if os(iOS)
            .task { await EnumSupportSections.observeTips() }
            #endif
            .tint(AppTheme.accent)
            .onOpenURL { url in
                controller.handleDeepLink(url)
            }
            .onChange(of: controller.voice.isSessionActive) { _, active in
                UIApplication.shared.isIdleTimerDisabled = active
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task {
                        await controller.refreshWorkspace()
                    }
                }
            }
        }
    }
}
