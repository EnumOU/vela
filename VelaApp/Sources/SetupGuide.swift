import SwiftUI
import VelaCore

struct SetupGuide: View {
    let controller: VoiceSessionController
    @State private var editServer = false
    private var connection: ConnectionStore { controller.connection }
    private var language: VoiceLanguage { connection.settings.language }
    private var check: WorkspaceCheck { connection.workspaceCheck }

    var body: some View {
        NavigationStack {
            if connection.resetIncomplete {
                ContentUnavailableView {
                    Label("Reset incomplete", systemImage: "lock")
                } description: {
                    Text("Some sign-in details or local tasks may still be on this device. Unlock it and retry to finish the reset.")
                } actions: {
                    Button("Retry") { controller.resetLocalState() }.primaryControl()
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if let server = connection.activeInstance {
                            serverStatus(server)
                        } else {
                            header
                            connectPrompt
                            EnumHelpLinks()
                        }
                    }
                    .frame(maxWidth: 520)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                }
                .background { EmberBackdrop() }
                .navigationTitle("Connect T3 Code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Picker("Language", selection: Binding(
                                get: { connection.settings.language },
                                set: { language in
                                    var settings = connection.settings
                                    settings.language = language
                                    connection.saveSettings(settings)
                                }
                            )) {
                                ForEach(VoiceLanguage.allCases) { Text($0.displayName).tag($0) }
                            }
                        } label: {
                            Label(connection.settings.language.shortCode, systemImage: "globe").labelStyle(.titleAndIcon)
                        }
                        .accessibilityLabel("Language")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { connection.leaveSetup() } label: {
                            Image(systemName: check.canChat ? "checkmark" : "xmark")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(check.canChat ? LocalizedStringKey("Done") : LocalizedStringKey("Not Now"))
                    }
                }
                .navigationDestination(isPresented: $editServer) {
                    ServerEditorView(connection: connection, chat: controller.chat, existing: connection.activeInstance)
                }
            }
        }
        .setupSheetSize()
        .interactiveDismissDisabled()
        .task(id: connection.workspaceEpoch) { await connection.checkSetup() }
    }

    private var header: some View {
        VStack(spacing: 14) {
            EmberOrbView(size: 64)
                .padding(.top, 16)
            Text("Welcome to Vela")
                .font(.largeTitle.weight(.bold))
                .tracking(-0.5)
                .foregroundStyle(AppTheme.ink)
                .accessibilityAddTraits(.isHeader)
            Text("Connect Vela to your T3 Code server and workspace.")
                .font(.body)
                .foregroundStyle(AppTheme.supportingText)
        }
        .multilineTextAlignment(.center).frame(maxWidth: .infinity)
    }

    private var connectPrompt: some View {
        VStack(alignment: .leading, spacing: 18) {
            action("Connect T3 Code") { connection.startConnection() }
            Text("Enter your T3 Code MCP address and project title. You can return anytime from Settings.")
                .font(.footnote)
                .foregroundStyle(AppTheme.supportingText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Text("Routine task decisions and links to conversations stay on this device. Resetting or reinstalling Vela clears them.")
                .font(.footnote)
                .foregroundStyle(AppTheme.supportingText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }

    private func serverStatus(_ server: T3InstanceConfig) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(server.name).font(.headline)
                Spacer()
                if check.canChat {
                    Button("Edit Server") { editServer = true }
                        .formControlTarget()
                }
            }
            LabeledContent("Workspace", value: server.assistantWorkspaceTitle)
            if check == .checking {
                ProgressView(check.message(language: language))
            } else {
                Label(check.message(language: language), systemImage: check.hasWorkspace ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(check.hasWorkspace ? AppTheme.accent : .primary)
                if !check.hasWorkspace && check != .signedOut {
                    Button("Check Again") {
                        Task { await connection.checkSetup() }
                    }.formControlTarget()
                }
                if check.canChat {
                    action("Open Today") { controller.chat.openSetupDraft() }
                } else {
                    action("Review Server Settings") { editServer = true }
                }
                Text("Routine task decisions and links to conversations stay on this device. Resetting or reinstalling Vela clears them.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.supportingText)
            }
        }
        .labeledContentStyle(DetailValueStyle())
        .padding(18)
        .velaCard(cornerRadius: 20)
    }

    private func action(_ title: LocalizedStringKey, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 4)
        }.primaryControl()
    }
}

private extension View {
    @ViewBuilder func setupSheetSize() -> some View {
        #if compiler(>=6.0)
        if #available(iOS 18, *) {
            presentationSizing(.page)
        } else {
            self
        }
        #else
        self
        #endif
    }
}
