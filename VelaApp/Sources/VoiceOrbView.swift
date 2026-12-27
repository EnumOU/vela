import SwiftUI
import VelaCore

struct VoiceOrbView: View {
    let state: VoiceEngineState
    let micLevel: Float
    let isCapturingSpeech: Bool
    let hasWatchedThreads: Bool
    let compact: Bool
    let onTap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var barColor: Color {
        switch state {
        case .idle:
            return hasWatchedThreads ? AppTheme.accent : .primary
        case .listening, .speaking:
            return AppTheme.accent
        case .transcribing, .processing:
            return .primary
        case .error:
            return .red
        }
    }

    private var isAnimatedState: Bool {
        switch state {
        case .listening, .transcribing, .processing, .speaking:
            return true
        case .idle, .error:
            return hasWatchedThreads
        }
    }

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
            VStack(spacing: 0) {
                EditionLandscape()
                    .frame(maxWidth: compact ? 210 : 460)
                if isAnimatedState { meter }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state == .processing || state == .transcribing)
        .accessibilityLabel(accessibilityText)
        .sensoryFeedback(.impact(weight: .light), trigger: state)
    }

    // Only the meter redraws at audio cadence. The illustration stays at rest.
    private var meter: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || !isAnimatedState)) { timeline in
            let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            let level = reduceMotion ? 0 : Double(micLevel)
            let heights = VoiceOrbWaveform.barHeights(for: orbPhase, time: time, micLevel: level, style: .iOS)

            waveformBars(heights: heights)
                .scaleEffect(0.55)
                .frame(height: 38)
        }
    }

    private func waveformBars(heights: [Double]) -> some View {
        HStack(spacing: 8) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: 6, height: CGFloat(heights[index]))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.16, dampingFraction: 0.78), value: micLevel)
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
