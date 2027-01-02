import SwiftUI
import VelaCore

private struct TaskBadgeSection: View {
    @ObservedObject var notifications: NotificationManager
    @AppStorage(NotificationManager.taskBadgeKey) private var enabled = true

    var body: some View {
        Section("App Icon") {
            Toggle("Show open task count", isOn: $enabled)
                .formControlTarget()
                .onChange(of: enabled) { _, show in
                    if show && notifications.badgePermission == .undecided {
                        Task { _ = await notifications.requestAuthorization() }
                    }
                }
            if enabled && notifications.badgePermission == .undecided {
                Button("Allow notifications") {
                    Task { _ = await notifications.requestAuthorization() }
                }
            } else if enabled && notifications.badgePermission == .disabled {
                Link("Enable badges in iOS Settings", destination: URL(string: UIApplication.openNotificationSettingsURLString)!)
            }
        }
    }
}

struct SettingsView: View {
    let controller: VoiceSessionController
    var voiceOnly = false
    @AppStorage("vela.greetingName") private var greetingName = ""
    @State private var confirmReset = false
    @State private var installationID: UUID?
    @State private var editingInstance: T3InstanceConfig?
    @State private var showServerEditor = false
    @State private var serverToRemove: T3InstanceConfig?
    @State private var openAIKeyDraft: String = ""
    @State private var settingsDraft: VoiceAppSettings = VoiceAppSettings()
    @State private var voiceTestStatus: String?
    @State private var isTestingVoice: Bool = false
    @State private var hasLoadedDraft: Bool = false
    @State private var reconnectingServerId: UUID?
    @State private var reconnectError: String?

    private var connection: ConnectionStore { controller.connection }
    private var language: VoiceLanguage { connection.settings.language }

    private var usesOpenAI: Bool {
        settingsDraft.sttEngine == .openAI || settingsDraft.ttsEngine == .openAI
    }

    private var appleSTTSupported: Bool {
        SpeechEngine.supportsAppleSpeechRecognition(for: settingsDraft.language)
    }

    private var appleTTSSupported: Bool {
        SpeechEngine.supportsAppleSpeechSynthesis(for: settingsDraft.language)
    }

    private var voiceSectionFooter: LocalizedStringKey {
        if (!appleSTTSupported || !appleTTSSupported) && openAIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Apple Speech does not support \(settingsDraft.language.displayName). Add an OpenAI API key to use voice in \(settingsDraft.language.displayName)."
        }
        if usesOpenAI && openAIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Add an API key to use OpenAI speech. Until then, Voice Mode uses Apple speech recognition and voice output."
        }
        switch (settingsDraft.sttEngine, settingsDraft.ttsEngine) {
        case (.openAI, .openAI):
            return "Uses OpenAI gpt-transcribe for speech recognition and gpt-audio-1.5 for spoken replies."
        case (.openAI, .appleSystem):
            return "Uses OpenAI gpt-transcribe for speech recognition and Apple voice for spoken replies."
        case (.appleSystem, .openAI):
            return "Uses Apple speech recognition and OpenAI gpt-audio-1.5 for spoken replies."
        case (.appleSystem, .appleSystem):
            return "Uses Apple speech recognition and voice output. No API key required."
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private var servers: some View {
        Section {
            ForEach(connection.instances) { instance in
                let authorized = connection.isInstanceAuthorized(instance)
                let signedOut = connection.isInstanceSignedOut(instance)
                let isSelected = instance.id == connection.activeInstance?.id
                let host = URL(string: instance.baseURLString)?.host ?? instance.baseURLString

                HStack(spacing: 8) {
                    Button {
                        if !isSelected { connection.selectInstance(instance) }
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(instance.name)
                                    .font(.body.weight(.medium))
                                Text(host)
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.supportingText)
                                if signedOut {
                                    Label("Signed out", systemImage: "exclamationmark.triangle")
                                        .font(.footnote)
                                } else if !authorized {
                                    Label("Not connected", systemImage: "exclamationmark.triangle")
                                        .font(.footnote)
                                }
                                if instance.usesCleartextPublicTransport {
                                    Label("Not encrypted", systemImage: "lock.open.trianglebadge.exclamationmark")
                                        .font(.footnote)
                                        .foregroundStyle(.orange)
                                }
                            }
                            .multilineTextAlignment(.leading)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(AppTheme.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])

                    if signedOut {
                        Button {
                            if instance.authMode == .oauth {
                                reconnectServer(instance)
                            } else {
                                editServer(instance)
                            }
                        } label: {
                            if reconnectingServerId == instance.id {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Reconnect")
                                    .font(.footnote.weight(.medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(reconnectingServerId != nil)
                    }

                    Button {
                        editServer(instance)
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.title2)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Edit \(instance.name)"))
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("Remove", systemImage: "trash", role: .destructive) { serverToRemove = instance }
                }
                .contextMenu {
                    if signedOut && instance.authMode == .oauth {
                        Button("Reconnect", systemImage: "key.fill") { reconnectServer(instance) }
                    }
                    Button("Edit", systemImage: "pencil") { editServer(instance) }
                    Button("Remove", systemImage: "trash", role: .destructive) { serverToRemove = instance }
                }
            }

            if let reconnectError {
                Label(reconnectError, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
            }

            Button("Add Server", systemImage: "plus") { editServer(nil) }
        } header: {
            Text("Servers")
                .foregroundStyle(AppTheme.supportingText)
        } footer: {
            if !connection.instances.isEmpty {
                Text("Select a server to use it. Use the Info button to edit the server or sign in.")
                    .foregroundStyle(AppTheme.supportingText)
            }
        }
    }

    private func editServer(_ server: T3InstanceConfig?) {
        editingInstance = server
        showServerEditor = true
    }

    private func reconnectServer(_ server: T3InstanceConfig) {
        reconnectingServerId = server.id
        reconnectError = nil
        Task {
            do {
                try await connection.connectInstanceOAuth(server)
            } catch {
                reconnectError = error.localizedDescription
            }
            reconnectingServerId = nil
        }
    }

    private var voiceSection: some View {
        Section {
            Picker("Speech Input", selection: $settingsDraft.sttEngine) {
                ForEach(STTEngineChoice.allCases) { engine in
                    if engine == .appleSystem && !appleSTTSupported {
                        Text("\(engine.displayName) (Unavailable for \(settingsDraft.language.displayName))")
                            .tag(engine)
                    } else {
                        Text(engine.displayName).tag(engine)
                    }
                }
            }
            .formControlTarget()

            Picker("Voice Output", selection: $settingsDraft.ttsEngine) {
                ForEach(TTSEngineChoice.allCases) { engine in
                    if engine == .appleSystem && !appleTTSSupported {
                        Text("\(engine.displayName) (Unavailable for \(settingsDraft.language.displayName))")
                            .tag(engine)
                    } else {
                        Text(engine.displayName).tag(engine)
                    }
                }
            }
            .formControlTarget()

            if !appleSTTSupported || !appleTTSSupported {
                Label(
                    "Apple Speech is unavailable for \(settingsDraft.language.displayName). Use OpenAI with an API key for voice.",
                    systemImage: "info.circle"
                )
                .font(.footnote)
                .foregroundStyle(AppTheme.supportingText)
            }

            if usesOpenAI || !appleSTTSupported || !appleTTSSupported {
                LabeledContent("OpenAI Key") {
                    SecureField("sk-…", text: $openAIKeyDraft)
                        .formControlTarget()
                        .accessibilityLabel("OpenAI API key")
                        .multilineTextAlignment(.trailing)
                        .textContentType(.none)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                if let keyError = connection.openAIKeySaveError {
                    Label(keyError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if settingsDraft.ttsEngine == .openAI {
                Picker("Voice", selection: $settingsDraft.openAIVoice) {
                    ForEach(OpenAIVoice.allCases) { voice in
                        Text(voice.displayName).tag(voice.rawValue)
                    }
                }
                .formControlTarget()

                let canTestVoice = !isTestingVoice && !openAIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button {
                    runVoiceTest()
                } label: {
                    HStack {
                        Label("Test Voice", systemImage: "speaker.wave.2")
                        if isTestingVoice {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(!canTestVoice)

                if let voiceTestStatus {
                    Text(voiceTestStatus)
                        .font(.caption)
                        .foregroundStyle(AppTheme.supportingText)
                }
            }

            if usesOpenAI {
                DisclosureGroup("Advanced") {
                    LabeledContent("Base URL") {
                        TextField("https://api.openai.com/v1", text: $settingsDraft.openAIBaseURL)
                            .formControlTarget()
                            .accessibilityLabel("Base URL")
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                    }
                    if let baseURL = URL(string: settingsDraft.openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                       EndpointSecurity.isCleartextPublicURL(baseURL) {
                        Label(
                            "Unencrypted HTTP on a public host is blocked for the OpenAI API key. Use HTTPS or a local address.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    }
                }
            }
        } header: {
            Text("Voice & Speech")
                .foregroundStyle(AppTheme.supportingText)
        } footer: {
            Text(voiceSectionFooter)
                .foregroundStyle(AppTheme.supportingText)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if voiceOnly {
                    voiceSection
                } else {
                    generalSettings
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .detailHeader(voiceOnly ? Text("Voice & Speech") : Text("Settings"), close: true)
            .navigationDestination(isPresented: $showServerEditor) {
                ServerEditorView(connection: connection, chat: controller.chat, existing: editingInstance)
            }
            .alert("Remove Server?", isPresented: Binding(
                get: { serverToRemove != nil },
                set: { if !$0 { serverToRemove = nil } }
            ), presenting: serverToRemove) { server in
                Button("Remove", role: .destructive) { connection.removeInstance(server) }
                Button("Cancel", role: .cancel) {}
            } message: { server in
                Text("This removes “\(server.name)”, its saved credentials, and its drafts from this device. Conversations stay on the server.")
            }
            .onAppear {
                if !voiceOnly && connection.isActiveInstanceConnected {
                    Task { await connection.refreshCapabilities(force: true) }
                }
                guard !hasLoadedDraft else { return }
                installationID = connection.installationID
                settingsDraft = connection.settings
                openAIKeyDraft = connection.openAIAPIKey
                hasLoadedDraft = true
            }
            .onDisappear {
                commitChanges()
            }
            .onChange(of: connection.activeInstanceId) { _, _ in
                settingsDraft.defaultModelSelection = connection.settings.defaultModelSelection
            }
            .onChange(of: connection.settings.defaultModelSelection) { _, choice in
                settingsDraft.defaultModelSelection = choice
            }
            .onChange(of: settingsDraft) { _, _ in
                commitChanges()
            }
        }
    }

    @ViewBuilder private var generalSettings: some View {
        Section {
            Button("Setup Guide", systemImage: "list.bullet.clipboard") {
                commitChanges()
                if connection.activeInstance == nil {
                    connection.startConnection()
                } else {
                    connection.reopenSetup()
                }
            }
        }
        servers

        if !connection.providerCapabilities.isEmpty {
            Section {
                Picker("Provider", selection: selectedProviderBinding) {
                    Text("Server default").tag("")
                    ForEach(connection.providerCapabilities) { provider in
                        Text(provider.displayName).tag(provider.providerInstanceId)
                    }
                }
                .formControlTarget()

                if let provider = activeDraftProvider {
                    Picker("Model", selection: selectedModelBinding(for: provider)) {
                        ForEach(provider.models) { model in
                            Text(model.label).tag(model.id)
                        }
                    }
                    .formControlTarget()

                    if let model = activeDraftModel(in: provider),
                       let effort = model.effortOption,
                       !effort.values.isEmpty {
                        Picker("Effort", selection: selectedEffortBinding(for: provider, model: model, effort: effort)) {
                            ForEach(effort.values, id: \.self) { level in
                                Text(ModelMenu.formatEffort(level)).tag(level)
                            }
                        }
                        .formControlTarget()
                    }
                }
            } header: {
                Text("Default Model")
                    .foregroundStyle(AppTheme.supportingText)
            } footer: {
                Text("Used for new conversations, including Voice Mode. Existing threads keep their model unless you choose another in the composer.")
                    .foregroundStyle(AppTheme.supportingText)
            }
        }

        voiceSection

        TaskBadgeSection(notifications: controller.notificationManager)

        Section(header: Text("Interaction").foregroundStyle(AppTheme.supportingText)) {
            TextField("Greeting name (optional)", text: $greetingName)
                .textContentType(.givenName)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .formControlTarget()

            Picker("Language", selection: $settingsDraft.language) {
                ForEach(VoiceLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            }
            .formControlTarget()

            Toggle("Launch in Voice Mode", isOn: $settingsDraft.autoStartListening)
                .formControlTarget()

            VStack(alignment: .leading, spacing: 4) {
                let seconds = settingsDraft.silenceTimeoutSeconds.formatted(.number.precision(.fractionLength(0...2)))
                LabeledContent("Pause before sending", value: "\(seconds) s")
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Slider(value: $settingsDraft.silenceTimeoutSeconds, in: 1.0...3.5, step: 0.25) {
                    Text("Pause before sending")
                }
                .accessibilityValue(Text("\(seconds) seconds"))
            }
        }

        Section {
            Toggle("Auto-settle routine threads", isOn: $settingsDraft.autoSettleRoutineThreads)
                .formControlTarget()
        } header: {
            Text("Routines")
                .foregroundStyle(AppTheme.supportingText)
        } footer: {
            Text("Automatically settles a routine’s bound thread after a clean completed run so it stays out of Needs attention. Skips open threads, unsent drafts, manual follow-ups, and reopened threads.")
                .foregroundStyle(AppTheme.supportingText)
        }

        EnumSupportSections()

        Section(header: Text("About").foregroundStyle(AppTheme.supportingText)) {
            HStack(spacing: 12) {
                Image(decorative: "AssistantEmblem")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Vela")
                            .font(.headline)
                        Text("v\(appVersion)")
                            .font(.caption)
                            .foregroundStyle(AppTheme.supportingText)
                    }
                    Text("Unofficial client for T3 Code.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.supportingText)
                }
            }
            .padding(.vertical, 2)
        }

        Section {
            Button("Reset Vela on This Device", role: .destructive) {
                confirmReset = true
            }
            .alert("Start over on this device?", isPresented: $confirmReset) {
                Button("Reset Vela", role: .destructive) {
                    controller.resetLocalState()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This clears saved servers, keys, settings, drafts, local tasks and notifications on this device. You’ll need to reconnect. Chats and notes stay on the host. T3 routines keep running.")
            }
        }
    }

    private func commitChanges() {
        guard hasLoadedDraft, installationID == connection.installationID else { return }
        connection.saveSettings(settingsDraft)
        if connection.openAIAPIKey != openAIKeyDraft {
            connection.openAIAPIKey = openAIKeyDraft
        }
    }

    private var activeDraftProvider: T3ProviderCapability? {
        if let instanceId = settingsDraft.defaultModelSelection?.instanceId,
           let match = connection.providerCapabilities.first(where: { $0.providerInstanceId == instanceId }) {
            return match
        }
        return nil
    }

    private func activeDraftModel(in provider: T3ProviderCapability) -> T3ModelCapability? {
        if let modelId = settingsDraft.defaultModelSelection?.model,
           let match = provider.models.first(where: { $0.id == modelId }) {
            return match
        }
        return nil
    }

    private var selectedProviderBinding: Binding<String> {
        Binding(
            get: { activeDraftProvider?.providerInstanceId ?? "" },
            set: { newId in
                if newId.isEmpty {
                    settingsDraft.defaultModelSelection = nil
                    return
                }
                guard let provider = connection.providerCapabilities.first(where: { $0.providerInstanceId == newId }),
                      let firstModel = provider.models.first else { return }
                let effort = firstModel.effortOption
                settingsDraft.defaultModelSelection = T3ModelSelection(
                    provider: provider.driverKind,
                    instanceId: provider.providerInstanceId,
                    model: firstModel.id,
                    effortOptionId: effort?.optionId,
                    effortValue: effort?.defaultValue ?? effort?.values.first
                )
            }
        )
    }

    private func selectedModelBinding(for provider: T3ProviderCapability) -> Binding<String> {
        Binding(
            get: { activeDraftModel(in: provider)?.id ?? "" },
            set: { newModelId in
                guard let model = provider.models.first(where: { $0.id == newModelId }) else { return }
                let effort = model.effortOption
                settingsDraft.defaultModelSelection = T3ModelSelection(
                    provider: provider.driverKind,
                    instanceId: provider.providerInstanceId,
                    model: model.id,
                    effortOptionId: effort?.optionId,
                    effortValue: effort?.defaultValue ?? effort?.values.first
                )
            }
        )
    }

    private func selectedEffortBinding(
        for provider: T3ProviderCapability,
        model: T3ModelCapability,
        effort: T3EffortOption
    ) -> Binding<String> {
        Binding(
            get: {
                settingsDraft.defaultModelSelection?.effortValue
                    ?? effort.defaultValue
                    ?? effort.values.first
                    ?? ""
            },
            set: { newEffort in
                settingsDraft.defaultModelSelection = T3ModelSelection(
                    provider: provider.driverKind,
                    instanceId: provider.providerInstanceId,
                    model: model.id,
                    effortOptionId: effort.optionId,
                    effortValue: newEffort
                )
            }
        )
    }

    private func runVoiceTest() {
        isTestingVoice = true
        voiceTestStatus = nil
        Task {
            do {
                try await controller.voice.testOpenAIVoice(settings: settingsDraft, apiKey: openAIKeyDraft)
                let voiceName = settingsDraft.openAIVoice.capitalized
                voiceTestStatus = L10n.string("Playing \(voiceName).", language: language)
            } catch {
                voiceTestStatus = L10n.string("Test failed. \(error.localizedDescription)", language: language)
            }
            isTestingVoice = false
        }
    }
}

struct ServerEditorView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    private enum Operation { case connecting, testing }
    private enum SaveAction { case save, connect, verify }

    let connection: ConnectionStore
    let chat: ChatStore
    let existing: T3InstanceConfig?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var urlString: String = ""
    @State private var workspaceTitle: String = "Assistant"
    @State private var authMode: T3AuthMode = .oauth
    @State private var runtimeMode: T3RuntimeMode = .approvalRequired
    @State private var bearerToken: String = ""
    @State private var statusMessage: String?
    @State private var statusIsError: Bool = false
    @State private var operation: Operation?
    @State private var confirmSave: SaveAction?
    @State private var savedId: UUID?
    @State private var advancedExpanded = false
    @State private var draftID = UUID()
    @State private var loaded = false

    private var language: VoiceLanguage { connection.settings.language }
    private var isConnectingServer: Bool { connection.panel == .connect }
    private var isCheckingWorkspace: Bool {
        isConnectingServer && savedId != nil && connection.isActiveInstanceConnected && connection.workspaceCheck == .checking
    }

    private var isBusy: Bool { operation != nil || isCheckingWorkspace }

    private var hasChanges: Bool {
        guard loaded else { return false }
        let baseline = original ?? T3InstanceConfig(id: effectiveId, name: "", baseURLString: "")
        return buildConfig(id: effectiveId) != baseline || (authMode == .bearerToken && !bearerToken.isEmpty)
    }

    private var effectiveId: UUID { savedId ?? existing?.id ?? draftID }
    private var original: T3InstanceConfig? { connection.instances.first { $0.id == effectiveId } }

    private func runtimeLabel(_ mode: T3RuntimeMode) -> LocalizedStringKey {
        switch mode {
        case .approvalRequired: return "Approval Required"
        case .autoAcceptEdits: return "Auto-Accept Edits"
        case .auto: return "Auto"
        case .fullAccess: return "Full Access"
        }
    }

    private func authLabel(_ mode: T3AuthMode) -> LocalizedStringKey {
        switch mode {
        case .oauth: return "OAuth 2.1 (Pairing Code)"
        case .bearerToken: return "Bearer Token"
        }
    }

    private func changeWarning(for action: SaveAction) -> String? {
        let draft = buildConfig(id: effectiveId)
        if draft.usesCleartextPublicTransport {
            let wasAlreadySameCleartext = original.map { $0.usesCleartextPublicTransport && $0.hasSameOrigin(as: draft) } ?? false
            if !wasAlreadySameCleartext {
                return L10n.string(
                    "This server URL uses unencrypted HTTP on a public host. Credentials will be sent without encryption. Continue anyway?",
                    language: language
                )
            }
        }
        guard let original else { return nil }
        if !original.hasSameOrigin(as: draft) {
            return L10n.string("Changing the server address removes the saved credentials and drafts for “\(original.name)” from this device.", language: language)
        }
        let replacingAccount = original.authMode != draft.authMode || original.mcpURL != draft.mcpURL
            || (authMode == .bearerToken && !bearerToken.isEmpty)
            || (action == .connect && authMode == .oauth && connection.isInstanceAuthorized(original))
        let hasDrafts = chat.drafts.contains { $0.key.serverID == original.id && !$0.value.isEmpty }
            || chat.pending.keys.contains { $0.serverID == original.id }
        if (replacingAccount || original.assistantWorkspaceTitle != draft.assistantWorkspaceTitle) && hasDrafts {
            return L10n.string("Changing accounts or workspaces removes unsent messages for “\(original.name)” from this device.", language: language)
        }
        return nil
    }

    private func buildConfig(id: UUID) -> T3InstanceConfig {
        var config = T3InstanceConfig(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURLString: urlString.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: authMode,
            defaultRuntimeMode: runtimeMode,
            assistantWorkspaceTitle: workspaceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if config.name.isEmpty { config.name = config.mcpURL?.host ?? "" }
        return config
    }

    private func primaryAction(canReuseCredentials: Bool) -> SaveAction {
        let needsSignIn = !canReuseCredentials || (isConnectingServer && connection.workspaceCheck == .denied)
        if existing == nil && authMode == .oauth && needsSignIn { return .connect }
        return isConnectingServer ? .verify : .save
    }

    private var editorTitle: Text {
        if isConnectingServer { return Text("Connect T3 Code") }
        return original == nil ? Text("Add Server") : Text("Edit Server")
    }

    var body: some View {
        let config = buildConfig(id: effectiveId)
        let canReuseCredentials = original.map {
            $0.authMode == authMode && $0.hasSameOrigin(as: config) && connection.isInstanceAuthorized($0)
        } ?? false
        let canSave = !config.name.isEmpty && config.mcpURL != nil
            && (authMode != .bearerToken || canReuseCredentials || !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let primary = primaryAction(canReuseCredentials: canReuseCredentials)
        let saveLabel: LocalizedStringKey = switch primary {
        case .save: "Save"
        case .verify where !hasChanges: "Check Again"
        default: "Save & Connect"
        }
        Form {
            if typeSize.isAccessibilitySize {
                editorTitle.font(.title2.bold()).accessibilityAddTraits(.isHeader)
            }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Server URL")
                        .font(.caption)
                        .foregroundStyle(AppTheme.supportingText)
                    TextField("https://server.example.org/mcp", text: $urlString, axis: .vertical)
                        .formControlTarget()
                        .lineLimit(1...4)
                        .accessibilityLabel("Server URL")
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                }
                .padding(.vertical, 2)

                if !urlString.isEmpty && config.mcpURL == nil {
                    Label("Enter an HTTP or HTTPS URL with a host name.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                } else if config.usesCleartextPublicTransport {
                    Label("Not encrypted: plain HTTP on a public host exposes credentials in transit.", systemImage: "lock.open.trianglebadge.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }

                LabeledContent("Workspace") {
                    TextField("Assistant", text: $workspaceTitle)
                        .formControlTarget()
                        .accessibilityLabel("Workspace")
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                }
            } footer: {
                Text("Enter your T3 Code MCP address and exact project title. Vela adds /mcp to a bare server address.")
            }

            if isCheckingWorkspace {
                ProgressView("Checking workspace…")
            } else if operation == .connecting {
                ProgressView("Connecting…")
            } else if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: statusIsError ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.callout)
                        .foregroundStyle(statusIsError ? Color.primary : AppTheme.accent)
                }
            } else if isConnectingServer && savedId != nil && !hasChanges && connection.workspaceCheck != .checking {
                Section {
                    Label(connection.workspaceCheck.message(language: language), systemImage: "exclamationmark.triangle")
                    if connection.workspaceCheck == .scratch {
                        Button("Done") { dismiss() }
                    }
                }
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $advancedExpanded) {
                    advancedFields(config: config, canReuseCredentials: canReuseCredentials)
                }
            }

            if authMode == .oauth && primary == .connect {
                Section {
                    Button("Save for Later") { requestSave(.save) }
                        .disabled(!canSave)
                } footer: {
                    Text("Save & Connect opens T3 sign-in. You can also save the server and sign in later.")
                }
            } else if authMode == .oauth && !isConnectingServer {
                Section {
                    Button {
                        requestSave(.connect)
                    } label: {
                        Label(
                            (canReuseCredentials || original.map { connection.isInstanceSignedOut($0) } == true)
                                ? LocalizedStringKey("Save & Reconnect via OAuth")
                                : LocalizedStringKey("Save & Connect via OAuth"),
                            systemImage: "key.fill"
                        )
                    }
                    .disabled(!canSave)
                } footer: {
                    Text("Save & Connect opens T3 sign-in. Save alone keeps the server for later.")
                }
            }

            if (authMode == .bearerToken || canReuseCredentials) && (!isConnectingServer || advancedExpanded) {
                Section {
                    Button {
                        runConnectionTest()
                    } label: {
                        HStack {
                            Text("Test Connection")
                            if operation == .testing {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isBusy || !canSave)
                    if !isConnectingServer {
                        Text("Testing leaves your changes unsaved. Tap Save to keep them.")
                            .font(.footnote).foregroundStyle(AppTheme.supportingText)
                    }
                }
            }
        }
        .disabled(isBusy)
        .scrollDismissesKeyboard(.interactively)
        .scrollContentBackground(.hidden)
        .background(AppTheme.canvas.ignoresSafeArea())
        .interactiveDismissDisabled(hasChanges || isBusy)
        .alert("Change Server Settings?", isPresented: Binding(
            get: { confirmSave != nil },
            set: { if !$0 { confirmSave = nil } }
        ), presenting: confirmSave) { action in
            Button(action == .save ? LocalizedStringKey("Save Changes") : LocalizedStringKey("Save and Connect"), role: .destructive) {
                save(action)
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(changeWarning(for: action) ?? "")
        }
        .modifier(EditorHeader(title: editorTitle, hasChanges: hasChanges, isBusy: isBusy,
                               canSave: canSave && (primary != .save || hasChanges),
                               saveLabel: saveLabel) {
            requestSave(primary)
        })
        .onAppear {
            guard !loaded else { return }
            if let existing {
                name = existing.name
                urlString = existing.baseURLString
                workspaceTitle = existing.assistantWorkspaceTitle
                authMode = existing.authMode
                runtimeMode = existing.defaultRuntimeMode
            }
            loaded = true
        }
        .onChange(of: config) { _, _ in
            if !isBusy { statusMessage = nil }
        }
        .onChange(of: bearerToken) { _, _ in statusMessage = nil }
    }

    @ViewBuilder private func advancedFields(config: T3InstanceConfig, canReuseCredentials: Bool) -> some View {
        LabeledContent("Name") {
            TextField(config.mcpURL?.host ?? "", text: $name)
                .formControlTarget()
                .accessibilityLabel("Server name")
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
        }

        Picker("Authentication", selection: $authMode) {
            ForEach(T3AuthMode.allCases) { mode in
                Text(authLabel(mode)).tag(mode)
            }
        }
        .formControlTarget()

        if authMode == .bearerToken {
            LabeledContent("Token") {
                SecureField(canReuseCredentials ? LocalizedStringKey("Keep saved token") : LocalizedStringKey("Bearer token"), text: $bearerToken)
                    .formControlTarget()
                    .accessibilityLabel("Bearer token")
                    .multilineTextAlignment(.trailing)
                    .textContentType(.none)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            Group {
                if canReuseCredentials {
                    Text("Leave blank to keep the saved token. Enter a new token to replace it.")
                } else {
                    Text("Enter a token for this server. Credentials are separate for each server.")
                }
            }
            .font(.footnote).foregroundStyle(AppTheme.supportingText)
        }

        Picker("New thread mode", selection: $runtimeMode) {
            ForEach(T3RuntimeMode.allCases) { mode in
                Text(runtimeLabel(mode)).tag(mode)
            }
        }
        .formControlTarget()
        Group {
            if runtimeMode == .fullAccess {
                Text("Full Access lets new threads act without routine approvals. Tools can still ask for confirmation. Use only with a trusted server.")
            } else {
                Text("This mode applies to new threads. Existing threads keep their mode. Review permissions in T3 Code.")
            }
        }
        .font(.footnote).foregroundStyle(AppTheme.supportingText)
    }

    private func persistConfig() -> T3InstanceConfig? {
        do {
            let config = try connection.saveServer(buildConfig(id: effectiveId),
                replacing: original?.id, token: authMode == .bearerToken ? bearerToken : nil)
            savedId = config.id
            bearerToken = ""
            return config
        } catch {
            statusMessage = error.localizedDescription
            statusIsError = true
            return nil
        }
    }

    private func requestSave(_ action: SaveAction) {
        if changeWarning(for: action) != nil { confirmSave = action } else { save(action) }
    }

    private func save(_ action: SaveAction) {
        // An unchanged OAuth retry must wait for fresh credentials before verification.
        let config: T3InstanceConfig
        if action == .connect, isConnectingServer, !hasChanges, let original {
            config = original
        } else {
            guard let saved = persistConfig() else { return }
            config = saved
        }
        statusMessage = nil
        statusIsError = false
        switch action {
        case .save:
            dismiss()
        case .verify:
            // Saving activates the server and starts workspace verification.
            break
        case .connect:
            operation = .connecting
            Task {
                defer { operation = nil }
                do {
                    try await connection.connectInstanceOAuth(config)
                    if connection.panel == .setup {
                        dismiss()
                    } else if connection.panel == .settings {
                        statusMessage = L10n.string("Connected successfully.", language: language)
                    }
                } catch {
                    statusMessage = L10n.string("Sign-in didn’t finish. Check the address and try again.", language: language)
                    statusIsError = true
                }
            }
        }
    }

    private func runConnectionTest() {
        let config = buildConfig(id: effectiveId)
        operation = .testing
        statusMessage = nil
        statusIsError = false
        Task {
            do {
                statusMessage = try await connection.testConnection(for: config, bearerToken: bearerToken)
                statusIsError = false
            } catch {
                statusMessage = WorkspaceCheck.failure(error).message(language: language)
                statusIsError = true
            }
            operation = nil
        }
    }
}
