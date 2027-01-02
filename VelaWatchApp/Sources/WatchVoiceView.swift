import SwiftUI
import VelaCore

struct WatchVoiceView: View {
    @ObservedObject var controller: WatchVoiceController

    @ObservedObject private var audioEngine: WatchAudioEngine
    @State private var confirmNewThread = false

    init(controller: WatchVoiceController) {
        self.controller = controller
        self.audioEngine = controller.audioEngine
    }

    private var accent: Color { Color("AccentColor") }

    var body: some View {
        TabView {
            voicePage
            threadPage
            NavigationStack {
                List { EnumHelpLinks() }.navigationTitle("Help & feedback")
            }
        }
        .tabViewStyle(.verticalPage)
        .onAppear {
            controller.onAppear()
        }
    }

    // MARK: - Page 1: Voice-First Orb

    private var voicePage: some View {
        ViewThatFits(in: .vertical) {
            voiceContent(compact: false)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                voiceContent(compact: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(orbTint.opacity(0.12).gradient, for: .tabView)
    }

    private func voiceContent(compact: Bool) -> some View {
        VStack(spacing: 6) {
            WatchVelaOrb(
                state: controller.state,
                micLevel: audioEngine.micLevel,
                compact: compact,
                onTap: { controller.handleOrbTap() }
            )
            .accessibilityLabel(orbAction)
            .disabled(controller.checkingConnection)

            Text(primaryCaption)
                .font(.footnote.weight(.medium))
                .foregroundStyle(captionColor)
                .lineLimit(controller.state.isBusy || controller.state == .speaking || controller.state == .idle ? 3 : nil)
                .privacySensitive()
            if let secondary = secondaryCaption {
                Text(secondary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(controller.isPhoneReachable ? 2 : nil)
                    .privacySensitive()
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 4)
    }

    private var orbAction: LocalizedStringKey {
        if controller.checkingConnection { return "Connecting to iPhone…" }
        if controller.state == .idle && !controller.isPhoneReachable { return "Reconnect and listen" }
        switch controller.state {
        case .idle: return "Start listening"
        case .listening: return "Send voice message"
        case .speaking: return "Interrupt and listen"
        case .sending, .working: return "Stop waiting and listen again"
        case .error: return "Try listening again"
        }
    }

    // MARK: - Page 2: Threaded Conversation & Controls

    private var threadPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Label(controller.currentThreadId != nil ? WatchL10n.string("Active Thread", language: controller.language) : controller.instanceName,
                      systemImage: controller.isPhoneReachable ? "iphone" : "iphone.slash")
                    .font(.footnote.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if !controller.isPhoneReachable {
                    Text("iPhone unreachable")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if controller.messages.isEmpty {
                    Text(verbatim: controller.language == .estonian
                             ? "Sõnumeid veel pole. Rääkimiseks puuduta häälekuval kera."
                             : "No messages yet. Tap the orb on the voice page to speak.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(controller.messages) { turn in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(turn.isUser ? LocalizedStringKey("You") : LocalizedStringKey("Vela"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(turn.isUser ? accent : .secondary)
                            Text(turn.text)
                                .font(.body)
                                .privacySensitive()
                            if !turn.isUser {
                                Button("Replay", systemImage: "speaker.wave.2") {
                                    controller.replayTurn(turn)
                                }
                                .disabled(controller.state.isBusy || controller.state == .listening)
                            }
                        }
                    }
                }

                Divider()

                Button("New Thread", systemImage: "plus.bubble") {
                    if controller.messages.isEmpty && !controller.state.isBusy {
                        controller.startNewConversation()
                    } else {
                        confirmNewThread = true
                    }
                }
                .confirmationDialog("Clear this Watch history and start a new thread?",
                                    isPresented: $confirmNewThread, titleVisibility: .visible) {
                    Button("Start New Thread", role: .destructive) { controller.startNewConversation() }
                    Button("Cancel", role: .cancel) {}
                }

                Button(controller.language == .estonian ? "English" : "Eesti", systemImage: "globe") {
                    controller.toggleLanguage()
                }
                .accessibilityLabel("Change language")
                .accessibilityValue(controller.language.displayName)
            }
            .padding(.horizontal, 4)
        }
        .containerBackground(.black.gradient, for: .tabView)
    }

    private var orbTint: Color {
        switch controller.state {
        case .idle: return accent.opacity(0.35)
        case .listening, .speaking: return accent
        case .sending, .working: return .white.opacity(0.55)
        case .error: return .red
        }
    }

    private var primaryCaption: String {
        switch controller.state {
        case .idle:
            if controller.checkingConnection {
                return WatchL10n.string("Connecting to iPhone…", language: controller.language)
            }
            guard controller.isPhoneReachable else {
                return WatchL10n.string("iPhone unreachable", language: controller.language)
            }
            if !controller.lastReplyText.isEmpty {
                return controller.lastReplyText
            }
            return WatchL10n.string("Tap to speak", language: controller.language)
        case .listening:
            return WatchL10n.string("Listening…", language: controller.language)
        case .sending:
            return WatchL10n.string("Sending…", language: controller.language)
        case .working(let status):
            return status
        case .speaking:
            return controller.lastReplyText.isEmpty
                ? WatchL10n.string("Speaking…", language: controller.language)
                : controller.lastReplyText
        case .error(let msg):
            return msg
        }
    }

    private var secondaryCaption: String? {
        switch controller.state {
        case .listening:
            return WatchL10n.string("Tap to send", language: controller.language)
        case .working where !controller.lastTranscript.isEmpty:
            return "“\(controller.lastTranscript)”"
        case .idle where controller.checkingConnection:
            return nil
        case .idle where !controller.isPhoneReachable:
            return WatchL10n.string("Bring iPhone nearby. Tap to reconnect and listen.", language: controller.language)
        case .idle where controller.voiceNotice != nil:
            return controller.voiceNotice
        case .idle where !controller.messages.isEmpty:
            let count = controller.messages.count
            return WatchL10n.string("\(count) messages", language: controller.language)
        default:
            return nil
        }
    }

    private var captionColor: Color {
        if case .error = controller.state {
            return Color(red: 1, green: 0.71, blue: 0.69)
        }
        return .primary
    }
}

private struct WatchVelaOrb: View {
    let state: WatchAssistantState
    let micLevel: Float
    let compact: Bool
    let onTap: () -> Void

    private var orbPhase: VoiceOrbPhase {
        switch state {
        case .idle: return .idle()
        case .listening: return .listening
        case .sending, .working: return .busy
        case .speaking: return .speaking
        case .error: return .error
        }
    }

    var body: some View {
        Button(action: onTap) {
            EmberOrbView(size: compact ? 76 : 102, phase: orbPhase, micLevel: micLevel)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}
