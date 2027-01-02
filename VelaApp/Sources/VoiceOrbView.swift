import SwiftUI
import VelaCore

struct VoiceOrbView: View {
    let state: VoiceEngineState
    let micLevel: Float
    let isCapturingSpeech: Bool
    let hasWatchedThreads: Bool
    let compact: Bool
    let onTap: () -> Void
    private var orbPhase: VoiceOrbPhase {
        switch state {
        case .idle:
            return .idle(ambientPulse: hasWatchedThreads)
        case .listening:
            return .listening
        case .transcribing, .processing:
            return .busy
        case .speaking:
            return .speaking
        case .error:
            return .error
        }
    }

    var body: some View {
        Button(action: onTap) {
            EmberOrbView(size: compact ? 144 : 218, phase: orbPhase, micLevel: micLevel)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(state == .processing || state == .transcribing)
        .accessibilityLabel(accessibilityText)
        .sensoryFeedback(.impact(weight: .light), trigger: state)
    }

    private var accessibilityText: LocalizedStringKey {
        switch state {
        case .idle: return "Start listening"
        case .listening: return isCapturingSpeech ? "Send voice message" : "Pause listening"
        case .transcribing: return "Transcribing your message"
        case .processing: return "Thinking"
        case .speaking: return "Interrupt and listen"
        case .error: return "Try listening again"
        }
    }
}
