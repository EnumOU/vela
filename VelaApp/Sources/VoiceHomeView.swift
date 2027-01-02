import SwiftUI
import VelaCore

/// Modal hands-free Voice Mode overlay launched from Home or any Chat thread.
struct VoiceHomeView: View {
    let controller: VoiceSessionController
    private var voice: VoiceCoordinator { controller.voice }
    private var connection: ConnectionStore { controller.connection }
    private var chat: ChatStore { controller.chat }
    @ObservedObject private var speechEngine: SpeechEngine

    init(controller: VoiceSessionController) {
        self.controller = controller
        self.speechEngine = controller.voice.speechEngine
    }

    @Environment(\.dynamicTypeSize) private var typeSize
    private var estonian: Bool { connection.settings.language == .estonian }
    @State private var showSpeechSettings = false
    @State private var showTranscriptSheet = false

    private var navTitle: String {
        if let raw = voice.focusedThread?.title, !raw.isEmpty {
            return ThreadDisplay.title(for: raw, language: connection.settings.language)
        }
        return L10n.string("Voice", language: connection.settings.language)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { available in
                ScrollView {
                    VStack(spacing: 18) {
                        if case .error(let message) = voice.state {
                            VStack(spacing: 16) {
                                EmberOrbView(size: 80, phase: .error)
                                Text("Voice unavailable")
                                    .font(.title2.bold())
                                    .foregroundStyle(AppTheme.ink)
                                    .accessibilityAddTraits(.isHeader)
                                Text(message)
                                    .font(.body)
                                    .foregroundStyle(AppTheme.supportingText)
                                recoveryAction
                            }
                            .multilineTextAlignment(.center)
                            .padding(24)
                            .velaCard(cornerRadius: 20)
                            .padding(.horizontal, 20)
                        } else {
                            VoiceOrbView(
                                state: voice.state,
                                micLevel: speechEngine.micLevel,
                                isCapturingSpeech: speechEngine.isCapturingSpeech,
                                hasWatchedThreads: !chat.watchedThreads.isEmpty,
                                compact: available.size.height < 400 || typeSize.isAccessibilitySize,
                                onTap: { voice.handleOrbTap() }
                            )
                            Text(stateTitle)
                                .font(.headline)
                                .foregroundStyle(AppTheme.accent)
                                .padding(.top, 24)
                                .padding(.horizontal, 22)
                                .multilineTextAlignment(.center)
                                .accessibilityAddTraits(.isHeader)
                            secondaryArea.padding(.horizontal, 22)
                        }
                        if typeSize.isAccessibilitySize { voiceControls }
                    }
                    .padding(.vertical)
                    .frame(maxWidth: 620, minHeight: available.size.height)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background { EmberBackdrop(voice: true) }
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { voice.closeVoiceMode() } label: {
                        Label("Close Voice Mode", systemImage: "xmark").labelStyle(.iconOnly)
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { voice.openVoiceConversation() } label: {
                        Label("Open in Chat", systemImage: "text.bubble").labelStyle(.iconOnly)
                    }
                }
            }
            .bottomControlBar {
                if !typeSize.isAccessibilitySize { voiceControls }
            }
            .sheet(isPresented: $showSpeechSettings, onDismiss: {
                voice.pauseHandsFreeSession()
                voice.statusBanner = nil
            }) {
                SettingsView(controller: controller, voiceOnly: true)
            }
            .sheet(isPresented: $showTranscriptSheet) {
                TranscriptHistoryView(voice: voice, chat: chat)
            }
        }
    }

    @ViewBuilder private var recoveryAction: some View {
        Group {
            switch voice.recovery {
            case .speechSettings:
                Button("Voice & Speech") {
                    voice.pauseHandsFreeSession()
                    showSpeechSettings = true
                }
            case .systemSettings:
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            case .retry:
                Button("Retry") { voice.handleOrbTap() }
            }
        }
        .primaryControl()
    }

    private var voiceControls: some View {
        let pause = voice.isSessionActive && (voice.state != .listening || speechEngine.isCapturingSpeech)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout())
        return VStack(spacing: 18) {
            layout {
                languageMenu
                if !typeSize.isAccessibilitySize { Spacer() }
                Button { showTranscriptSheet = true } label: {
                    Label("Transcript", systemImage: "text.alignleft")
                    if !chat.watchedThreads.isEmpty {
                        Text(chat.watchedThreads.count, format: .number)
                    }
                }
                .accessibilityValue(Text("\(chat.watchedThreads.count) in progress"))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(AppTheme.supportingText)
            .padding(.horizontal, 18)
            .frame(minHeight: 44)

            HStack(spacing: 8) {
                Button {
                    if pause { voice.pauseHandsFreeSession() }
                    else { showTranscriptSheet = true }
                } label: {
                    Label(pause ? LocalizedStringKey("Pause listening") : "Voice transcript",
                          systemImage: pause ? "pause.fill" : "text.alignleft")
                        .labelStyle(.iconOnly)
                        .frame(width: 50, height: 50)
                        .contentShape(Circle())
                }
                if case .error = voice.state {
                    Spacer()
                } else {
                    Button { voice.handleOrbTap() } label: {
                        HStack(spacing: 7) {
                            if voice.state == .listening && speechEngine.isCapturingSpeech {
                                Text(verbatim: estonian ? "Saada kohe" : "Send now")
                                Image(systemName: "arrow.up")
                            } else if voice.state == .listening {
                                Label("Pause", systemImage: "pause.fill")
                            } else if voice.state == .speaking {
                                Label(estonian ? "Katkesta" : "Interrupt", systemImage: "mic.fill")
                            } else if voice.state == .idle {
                                Label(estonian ? "Räägi" : "Talk", systemImage: "mic.fill")
                            } else {
                                Text(stateTitle)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(EmberActionStyle())
                    .disabled(voice.state == .processing || voice.state == .transcribing)
                }
                Button { voice.openVoiceConversation() } label: {
                    Label("Type in Chat", systemImage: "keyboard")
                        .labelStyle(.iconOnly)
                        .frame(width: 50, height: 50)
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.ink)
            .padding(8)
            .background(AppTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(AppTheme.cardBorder))
            .shadow(color: AppTheme.lightShadow, radius: 12, y: 3)
        }
        .frame(maxWidth: 430)
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }

    private var stateTitle: String {
        let lang = connection.settings.language
        switch voice.state {
        case .idle:
            return L10n.string("Ready", language: lang)
        case .listening:
            return L10n.string("Listening", language: lang)
        case .transcribing:
            return L10n.string("Transcribing…", language: lang)
        case .processing:
            return L10n.string("Thinking…", language: lang)
        case .speaking:
            return L10n.string("Speaking", language: lang)
        case .error(let msg):
            return msg
        }
    }

    @ViewBuilder
    private var secondaryArea: some View {
        let partial = speechEngine.partialTranscript
        let lastTurn = voice.turns.last

        if let banner = voice.statusBanner {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(AppTheme.attention)
                Text(banner)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.ink)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .velaCard(cornerRadius: 14, shadow: false)
            if voice.recovery == .speechSettings { recoveryAction }
        } else {
            let caption = voice.state == .listening && !partial.isEmpty ? partial : lastTurn?.text
            if let caption {
                Button { showTranscriptSheet = true } label: {
                    Text(verbatim: caption)
                        .font(.title.weight(.medium))
                        .tracking(-0.5)
                        .foregroundStyle(AppTheme.ink)
                        .multilineTextAlignment(.center)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 5)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .privacySensitive()
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the transcript")
            } else if voice.state == .idle {
                Text(verbatim: estonian ? "Alustamiseks puuduta „Räägi“." : "Tap Talk to begin.")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(AppTheme.ink)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var languageMenu: some View {
        Menu {
            Picker("Language", selection: Binding(
                get: { connection.settings.language },
                set: { language in
                    var next = connection.settings
                    next.language = language
                    connection.saveSettings(next)
                    if case .error = voice.state {
                        voice.pauseHandsFreeSession()
                        voice.statusBanner = nil
                    }
                }
            )) {
                ForEach(VoiceLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            }
        } label: {
            Label(connection.settings.language.displayName, systemImage: "globe")
            Image(systemName: "chevron.down").font(.caption)
        }
        .accessibilityLabel("Language")
        .accessibilityValue(connection.settings.language.displayName)
    }
}

struct TranscriptHistoryView: View {
    let voice: VoiceCoordinator
    let chat: ChatStore
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            List {
                if !chat.watchedThreads.isEmpty {
                    Section(header: Text("In Progress").foregroundStyle(AppTheme.supportingText)) {
                        ForEach(chat.watchedThreads) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(ThreadDisplay.title(for: item.title))
                                    .font(.subheadline.weight(.medium))
                                Text("\(item.instanceName) · \((item.lastKnownStatus ?? "running").capitalized)")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.supportingText)
                            }
                        }
                    }
                }

                Section(header: Text("Transcript").foregroundStyle(AppTheme.supportingText)) {
                    if voice.turns.isEmpty {
                        ContentUnavailableView(
                            "No Voice Messages",
                            systemImage: "waveform",
                            description: Text("Your voice conversation history appears here.")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(voice.turns.reversed()) { turn in
                            VStack(alignment: .leading, spacing: 4) {
                                let metadata = typeSize.isAccessibilitySize
                                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                                    : AnyLayout(HStackLayout())
                                metadata {
                                    Text(turn.role.displayLabel)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(turn.role == .user ? AppTheme.accent : AppTheme.supportingText)
                                    if !typeSize.isAccessibilitySize { Spacer() }
                                    Text(turn.timestamp, style: .time)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(AppTheme.supportingText)
                                }
                                Text(turn.text)
                                    .font(.body)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .detailHeader(Text("Transcript"), close: true)
        }
    }
}
