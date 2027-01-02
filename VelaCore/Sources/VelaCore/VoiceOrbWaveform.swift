import Foundation

/// Platform-agnostic visual state for the 5-bar Voice Orb waveform.
public enum VoiceOrbPhase: Equatable, Sendable {
    case idle(ambientPulse: Bool = false)
    case listening
    case busy
    case speaking
    case error
}

/// Sizing and motion parameters for the 5-bar Voice Orb waveform.
public struct VoiceOrbWaveformStyle: Equatable, Sendable {
    public var breathingFrequency: Double
    public var listeningHaloScale: Double
    public var speakingHaloScale: Double
    public var busyHaloScale: Double
    public var idleBaseHeight: Double
    public var idleWeightScale: Double
    public var idleAmbientAmplitude: Double
    public var listeningMinLevel: Double
    public var listeningMinHeight: Double
    public var listeningMaxHeight: Double
    public var listeningBoostScale: Double
    public var listeningFlutterScale: Double
    public var busyBaseHeight: Double
    public var busyTravelScale: Double
    public var speakingBaseHeight: Double
    public var speakingAmplitudeScale: Double
    public var speakingHarmonicBlend: Double
    public var errorFlatHeight: Double?

    public init(
        breathingFrequency: Double,
        listeningHaloScale: Double,
        speakingHaloScale: Double,
        busyHaloScale: Double,
        idleBaseHeight: Double,
        idleWeightScale: Double,
        idleAmbientAmplitude: Double,
        listeningMinLevel: Double,
        listeningMinHeight: Double,
        listeningMaxHeight: Double,
        listeningBoostScale: Double,
        listeningFlutterScale: Double,
        busyBaseHeight: Double,
        busyTravelScale: Double,
        speakingBaseHeight: Double,
        speakingAmplitudeScale: Double,
        speakingHarmonicBlend: Double,
        errorFlatHeight: Double?
    ) {
        self.breathingFrequency = breathingFrequency
        self.listeningHaloScale = listeningHaloScale
        self.speakingHaloScale = speakingHaloScale
        self.busyHaloScale = busyHaloScale
        self.idleBaseHeight = idleBaseHeight
        self.idleWeightScale = idleWeightScale
        self.idleAmbientAmplitude = idleAmbientAmplitude
        self.listeningMinLevel = listeningMinLevel
        self.listeningMinHeight = listeningMinHeight
        self.listeningMaxHeight = listeningMaxHeight
        self.listeningBoostScale = listeningBoostScale
        self.listeningFlutterScale = listeningFlutterScale
        self.busyBaseHeight = busyBaseHeight
        self.busyTravelScale = busyTravelScale
        self.speakingBaseHeight = speakingBaseHeight
        self.speakingAmplitudeScale = speakingAmplitudeScale
        self.speakingHarmonicBlend = speakingHarmonicBlend
        self.errorFlatHeight = errorFlatHeight
    }

    public static let iOS = VoiceOrbWaveformStyle(
        breathingFrequency: 2.2,
        listeningHaloScale: 0.14,
        speakingHaloScale: 0.06,
        busyHaloScale: 0.04,
        idleBaseHeight: 14,
        idleWeightScale: 16,
        idleAmbientAmplitude: 6,
        listeningMinLevel: 0.08,
        listeningMinHeight: 14,
        listeningMaxHeight: 64,
        listeningBoostScale: 44,
        listeningFlutterScale: 8,
        busyBaseHeight: 14,
        busyTravelScale: 26,
        speakingBaseHeight: 14,
        speakingAmplitudeScale: 42,
        speakingHarmonicBlend: 0.35,
        errorFlatHeight: 12
    )

    public static let watch = VoiceOrbWaveformStyle(
        breathingFrequency: 2.4,
        listeningHaloScale: 0.12,
        speakingHaloScale: 0.05,
        busyHaloScale: 0.04,
        idleBaseHeight: 8,
        idleWeightScale: 12,
        idleAmbientAmplitude: 0,
        listeningMinLevel: 0.10,
        listeningMinHeight: 9,
        listeningMaxHeight: 40,
        listeningBoostScale: 26,
        listeningFlutterScale: 5,
        busyBaseHeight: 10,
        busyTravelScale: 18,
        speakingBaseHeight: 10,
        speakingAmplitudeScale: 26,
        speakingHarmonicBlend: 0,
        errorFlatHeight: nil
    )
}

/// Shared 5-bar waveform and breathing-phase math for iOS and watchOS Voice Orbs.
public enum VoiceOrbWaveform {
    public static let barWeights: [Double] = [0.38, 0.72, 1.0, 0.72, 0.38]

    public static func breathingPhase(at time: TimeInterval, style: VoiceOrbWaveformStyle) -> Double {
        0.5 + 0.5 * sin(time * style.breathingFrequency)
    }

    public static func haloScale(
        for phase: VoiceOrbPhase,
        time: TimeInterval,
        micLevel: Double,
        style: VoiceOrbWaveformStyle
    ) -> Double {
        let breathe = breathingPhase(at: time, style: style)
        switch phase {
        case .listening:
            return 1.0 + micLevel * style.listeningHaloScale
        case .speaking:
            return 1.0 + breathe * style.speakingHaloScale
        case .busy:
            return 1.0 + breathe * style.busyHaloScale
        case .idle, .error:
            return 1.0
        }
    }

    public static func outerRingScale(
        for phase: VoiceOrbPhase,
        time: TimeInterval,
        micLevel: Double,
        style: VoiceOrbWaveformStyle
    ) -> Double {
        if case .listening = phase {
            return 1.0 + micLevel * 0.08
        }
        return 1.0 + breathingPhase(at: time, style: style) * 0.02
    }

    public static func barHeights(
        for phase: VoiceOrbPhase,
        time: TimeInterval,
        micLevel: Double,
        style: VoiceOrbWaveformStyle
    ) -> [Double] {
        barWeights.enumerated().map { index, weight in
            barHeight(index: index, weight: weight, phase: phase, time: time, micLevel: micLevel, style: style)
        }
    }

    public static func barHeight(
        index: Int,
        weight: Double,
        phase: VoiceOrbPhase,
        time: TimeInterval,
        micLevel: Double,
        style: VoiceOrbWaveformStyle
    ) -> Double {
        let offset = Double(index) * 0.75
        switch phase {
        case .idle(let ambientPulse):
            let wave = ambientPulse ? (0.5 + 0.5 * sin(time * 2.0 + offset)) * style.idleAmbientAmplitude : 0
            return style.idleBaseHeight + weight * style.idleWeightScale + wave
        case .listening:
            let voiceBoost = max(style.listeningMinLevel, micLevel) * style.listeningBoostScale
            let flutter = (0.5 + 0.5 * sin(time * 9.0 + offset)) * style.listeningFlutterScale * max(0.2, micLevel)
            return min(style.listeningMaxHeight, max(style.listeningMinHeight, style.listeningMinHeight + (voiceBoost + flutter) * weight))
        case .busy:
            let travel = 0.5 + 0.5 * sin(time * 5.2 - offset)
            return style.busyBaseHeight + travel * style.busyTravelScale * weight
        case .speaking:
            let cadence = 0.5 + 0.5 * sin(time * 7.5 + offset * 1.3)
            let harmonic = 0.5 + 0.5 * cos(time * 4.3 - offset)
            let blend = cadence * (1.0 - style.speakingHarmonicBlend) + harmonic * style.speakingHarmonicBlend
            return style.speakingBaseHeight + blend * style.speakingAmplitudeScale * weight
        case .error:
            return style.errorFlatHeight ?? (style.idleBaseHeight + weight * style.idleWeightScale)
        }
    }
}

#if os(iOS) || os(watchOS)
import SwiftUI

/// A static mark at text sizes, or a breathing, level-responsive orb in Voice.
public struct EmberOrbView: View {
    private let size: CGFloat
    private let phase: VoiceOrbPhase?
    private let micLevel: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    #if os(watchOS)
    @Environment(\.isLuminanceReduced) private var dimmed
    private let style = VoiceOrbWaveformStyle.watch
    #else
    private let dimmed = false
    private let style = VoiceOrbWaveformStyle.iOS
    #endif

    public init(size: CGFloat, phase: VoiceOrbPhase? = nil, micLevel: Float = 0) {
        self.size = size
        self.phase = phase
        self.micLevel = micLevel
    }

    public var body: some View {
        Group {
            if let phase, phase != .error, !reduceMotion, !dimmed, animates(phase) {
                TimelineView(.animation(minimumInterval: 1 / 30)) { tick in
                    orb(phase, time: tick.date.timeIntervalSinceReferenceDate, level: Double(micLevel))
                }
            } else {
                orb(phase ?? .idle(), time: 0, level: 0)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func animates(_ phase: VoiceOrbPhase) -> Bool {
        #if os(watchOS)
        return phase != .idle()
        #else
        return true
        #endif
    }

    private func orb(_ phase: VoiceOrbPhase, time: Double, level: Double) -> some View {
        let halo = VoiceOrbWaveform.haloScale(for: phase, time: time, micLevel: level, style: style)
        let rim = VoiceOrbWaveform.outerRingScale(for: phase, time: time, micLevel: level, style: style)
        let rose = Color(red: 0.94, green: 0.13, blue: 0.29)
        let coral = Color(red: 1, green: 0.32, blue: 0.14)
        let gold = Color(red: 1, green: 0.75, blue: 0.26)
        let dark = scheme == .dark
        let speed = phase == .busy ? 1.4 : phase == .idle() ? 0.32 : 0.65
        let breathe = sin(time * speed)
        return Canvas { context, bounds in
            let unit = bounds.width / 2
            context.translateBy(x: unit, y: unit)
            context.scaleBy(x: unit, y: unit)
            let glow = phase == .error ? rose : coral
            context.fill(Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                         with: .radialGradient(Gradient(stops: [
                            .init(color: glow.opacity(dark ? 0.56 : 0.40), location: 0.25),
                            .init(color: glow.opacity(dark ? 0.20 : 0.12), location: 0.65),
                            .init(color: .clear, location: 0.96)
                         ]), center: .zero, startRadius: 0.20, endRadius: 0.98))
            context.scaleBy(x: 0.60, y: 0.60)
            let palette = [coral, rose, rose, coral, gold, gold, coral]
            for i in 0..<palette.count {
                var layer = context
                let t = Double(i)
                let wave = sin(t * 2.4 + time * speed)
                layer.rotate(by: .radians(t * 2 * .pi / 7 + 0.14 * breathe + 0.12 * wave))
                let scale = (0.93 + 0.04 * wave) * (1 + (halo - 1) * 0.62)
                layer.scaleBy(x: scale, y: scale)
                var petal = Path()
                petal.move(to: CGPoint(x: -0.74, y: -0.12))
                petal.addCurve(to: CGPoint(x: 0.94, y: -0.38),
                               control1: CGPoint(x: -0.55, y: -0.92), control2: CGPoint(x: 0.65, y: -0.98))
                petal.addCurve(to: CGPoint(x: 0.23, y: 0.76),
                               control1: CGPoint(x: 1.34, y: 0.22), control2: CGPoint(x: 0.65, y: 0.67))
                petal.addCurve(to: CGPoint(x: -0.74, y: -0.12),
                               control1: CGPoint(x: -0.44, y: 0.94), control2: CGPoint(x: -0.89, y: 0.54))
                layer.fill(petal, with: .linearGradient(
                    Gradient(colors: [.white.opacity(0.13), palette[i].opacity(0.24), palette[i].opacity(0.88)]),
                    startPoint: CGPoint(x: -0.62, y: 0.35), endPoint: CGPoint(x: 0.93, y: -0.18)))
                layer.stroke(petal, with: .color(.white.opacity(0.31)), lineWidth: 0.007)
                if size > 30 {
                    layer.scaleBy(x: 1.12 * rim, y: 1.14 * rim)
                    layer.stroke(petal, with: .linearGradient(
                        Gradient(colors: [glow.opacity(0.09), .white.opacity(dark ? 0.54 : 0.32), glow.opacity(0.42)]),
                        startPoint: CGPoint(x: -1, y: 0), endPoint: CGPoint(x: 1, y: 0)),
                        lineWidth: max(0.005, 0.6 / size))
                }
            }
            context.fill(Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                         with: .radialGradient(Gradient(stops: [
                            .init(color: .white, location: 0),
                            .init(color: Color(red: 1, green: 0.92, blue: 0.69), location: 0.21),
                            .init(color: gold.opacity(0.91), location: 0.49),
                            .init(color: coral.opacity(0), location: 1)
                         ]), center: CGPoint(x: -0.05, y: -0.065), startRadius: 0, endRadius: 0.83 * halo))
        }
        .frame(width: size * 1.44, height: size * 1.44)
        .saturation(phase == .error ? 0.7 : 1)
    }
}
#endif
