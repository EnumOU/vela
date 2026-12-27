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
