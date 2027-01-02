import SwiftUI
import VelaCore

struct MainTabView: View {
    @Bindable var controller: VoiceSessionController

    private var showSettings: Binding<Bool> {
        Binding(
            get: { controller.connection.panel == .settings },
            set: { controller.connection.panel = $0 ? .settings : nil }
        )
    }

    var body: some View {
        @Bindable var connection = controller.connection
        @Bindable var voice = controller.voice

        TabView(selection: $controller.selectedTab) {
            ChatFeedView(controller: controller, showSettings: showSettings)
                .tabItem { Label("Today", systemImage: "text.bubble") }
                .badge(controller.chat.actionableCount)
                .tag(AssistantTab.chat)

            TasksView(controller: controller, showSettings: showSettings)
                .tabItem { Label("Tasks", systemImage: "checklist") }
                .badge(controller.routineTasks.openBadgeCount)
                .tag(AssistantTab.tasks)

            RoutinesView(controller: controller, showSettings: showSettings)
                .tabItem { Label("Routines", systemImage: "repeat") }
                .tag(AssistantTab.routines)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .tint(AppTheme.accent)
        .onAppear {
            controller.onAppAppear()
        }
        .sheet(item: $connection.panel) { panel in
            Group {
                switch panel {
                case .setup: SetupGuide(controller: controller)
                case .connect:
                    NavigationStack {
                        ServerEditorView(connection: connection, chat: controller.chat, existing: nil)
                    }
                case .settings: SettingsView(controller: controller)
                }
            }
            .tint(AppTheme.accent)
            .presentationBackground(AppTheme.canvas)
        }
        .fullScreenCover(isPresented: $voice.isVoiceOverlayPresented) {
            VoiceHomeView(controller: controller)
                .tint(AppTheme.accent)
        }
    }
}
