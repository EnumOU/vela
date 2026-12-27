import SwiftUI

@main
struct VelaWatchApp: App {
    @StateObject private var controller = WatchVoiceController()

    var body: some Scene {
        WindowGroup {
            WatchVoiceView(controller: controller)
                .environment(\.locale, Locale(identifier: controller.language.rawValue))
        }
    }
}
