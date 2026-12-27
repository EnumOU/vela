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

    @Environment(\.colorScheme) private var colorScheme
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
                    VStack(spacing: 16) {
                        if case .error(let message) = voice.state {
                            VStack(spacing: 16) {
                                Text("Voice unavailable")
                                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                                Text(message).font(.body)
                                recoveryAction
                                Button("Type in Chat") { voice.openVoiceConversation() }
                                    .formControlTarget()
                            }
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        } else {
                            VoiceOrbView(
                                state: voice.state,
                                micLevel: speechEngine.micLevel,
                                isCapturingSpeech: speechEngine.isCapturingSpeech,
                                hasWatchedThreads: !chat.watchedThreads.isEmpty,
                                compact: available.size.height < 400,
                                onTap: { voice.handleOrbTap() }
                            )
                            Text(stateTitle)
                                .font(.custom("Georgia-Italic", size: 39, relativeTo: .largeTitle))
                                .foregroundStyle(colorScheme == .dark ? AppTheme.accent : AppTheme.ink)
                                .padding(.horizontal, 22)
                                .multilineTextAlignment(.center)
                                .accessibilityAddTraits(.isHeader)
                            secondaryArea.padding(.horizontal, 22)
                        }
                    }
                    .padding(.vertical)
                    .frame(maxWidth: 620, minHeight: available.size.height)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { voice.closeVoiceMode() } label: {
                        Label("Close Voice Mode", systemImage: "xmark").pageIcon()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { voice.openVoiceConversation() } label: {
                        Label("Open in Chat", systemImage: "text.bubble").pageIcon()
                    }
                }
            }
            .bottomControlBar { voiceControls }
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
        HStack {
            languageMenu
                .font(.subheadline.monospaced().weight(.medium))
                .frame(width: 52, height: 52)
                .overlay(Circle().strokeBorder(AppTheme.ink.opacity(0.3)))
            Spacer()
            Button { voice.toggleHandsFreeSession() } label: {
                Label(voice.isSessionActive ? LocalizedStringKey("Pause listening") : LocalizedStringKey("Start listening"),
                      systemImage: voice.isSessionActive ? "pause.fill" : "mic.fill")
                    .labelStyle(.iconOnly)
                    .font(.title)
                    .foregroundStyle(AppTheme.canvas)
                    .frame(width: 72, height: 72)
                    .background(colorScheme == .dark ? AppTheme.accent : AppTheme.ink, in: Circle())
            }
            Spacer()
            Button { showTranscriptSheet = true } label: {
                Image(systemName: "text.alignleft")
                    .font(.title3)
                    .frame(width: 52, height: 52)
                    .contentShape(Circle())
                    .overlay(Circle().strokeBorder(AppTheme.ink.opacity(0.3)))
                    .overlay(alignment: .topTrailing) {
                        if !chat.watchedThreads.isEmpty {
                            Text(chat.watchedThreads.count, format: .number)
                                .font(.caption.monospacedDigit())
                                .padding(4)
                                .background(AppTheme.canvas, in: Circle())
                        }
                    }
            }
            .accessibilityLabel("Voice transcript")
            .accessibilityValue(Text("\(chat.watchedThreads.count) in progress"))
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .foregroundStyle(AppTheme.ink)
        .frame(maxWidth: 410)
        .padding(.horizontal, 38)
        .padding(.vertical, 16)
    }

    private var stateTitle: String {
        let lang = connection.settings.language
        switch voice.state {
        case .idle:
            if !chat.watchedThreads.isEmpty {
                return L10n.string("Working in background", language: lang)
            }
            return L10n.string("Tap to talk", language: lang)
        case .listening:
            if speechEngine.isCapturingSpeech {
                return L10n.string("Listening · Tap to send", language: lang)
            }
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
                    .foregroundStyle(.orange)
                Text(banner)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.supportingText)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if voice.recovery == .speechSettings { recoveryAction }
        } else if !partial.isEmpty {
            Text(partial)
                .font(.body)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
        } else if let lastTurn {
            Button {
                showTranscriptSheet = true
            } label: {
                Text(lastTurn.text)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.supportingText)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the transcript")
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
            Text(connection.settings.language.shortCode)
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
                                        .font(.caption)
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
