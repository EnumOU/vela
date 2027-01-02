import Foundation
import os
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Configuration for energy-based voice activity detection and PCM16 capture.
public struct VADConfiguration: Equatable, Sendable {
    public var sampleRate: Int
    public var preRollSamples: Int
    public var maxUtteranceSamples: Int
    public var speechRMSThreshold: Float
    /// When set, allow the onset threshold to drop in a quiet environment.
    public var minimumSpeechRMSThreshold: Float?
    public var continuationRMSMultiplier: Float
    public var requiredSpeechFrames: Int

    public init(
        sampleRate: Int = 16_000,
        preRollSamples: Int = 8_000,
        maxUtteranceSamples: Int = 960_000,
        speechRMSThreshold: Float = 0.022,
        minimumSpeechRMSThreshold: Float? = nil,
        continuationRMSMultiplier: Float = 1.0,
        requiredSpeechFrames: Int = 2
    ) {
        self.sampleRate = sampleRate
        self.preRollSamples = preRollSamples
        self.maxUtteranceSamples = maxUtteranceSamples
        self.speechRMSThreshold = speechRMSThreshold
        self.minimumSpeechRMSThreshold = minimumSpeechRMSThreshold
        self.continuationRMSMultiplier = continuationRMSMultiplier
        self.requiredSpeechFrames = requiredSpeechFrames
    }

    public static let iOSDefault = VADConfiguration(minimumSpeechRMSThreshold: 0.005)

    public static let watchDefault = VADConfiguration(
        sampleRate: 16_000,
        preRollSamples: 7_200,
        maxUtteranceSamples: 352_000, // 22s at 16 kHz
        speechRMSThreshold: 0.022,
        continuationRMSMultiplier: 0.72,
        requiredSpeechFrames: 1
    )
}

/// Thread-safe PCM16 accumulator with pre-roll ring buffer and RMS energy VAD
/// shared between iOS and watchOS capture engines.
public final class VADAudioCaptureBuffer: Sendable {
    public struct StepResult: Equatable, Sendable {
        public let capturingSpeech: Bool
        public let shouldFinalize: Bool

        public init(capturingSpeech: Bool, shouldFinalize: Bool) {
            self.capturingSpeech = capturingSpeech
            self.shouldFinalize = shouldFinalize
        }
    }

    private struct State: Sendable {
        var preRoll: [Int16] = []
        var captured: [Int16] = []
        var isCapturing: Bool = false
        var consecutiveSpeechFrames: Int = 0
        var backgroundRMS: Float?
        var lastSpeechTime: Date?
        var speechStartTime: Date?
    }

    public let configuration: VADConfiguration
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public init(configuration: VADConfiguration = .iOSDefault) {
        self.configuration = configuration
    }

    public func reset() {
        state.withLock { s in
            s.preRoll.removeAll(keepingCapacity: true)
            s.captured.removeAll(keepingCapacity: true)
            s.isCapturing = false
            s.consecutiveSpeechFrames = 0
            s.backgroundRMS = nil
            s.lastSpeechTime = nil
            s.speechStartTime = nil
        }
    }

    public func append(
        samples: [Int16],
        rms: Float,
        silenceTimeout: Double,
        now: Date = Date()
    ) -> StepResult {
        state.withLock { s in
            let speechToBackgroundRatio: Float = 3
            var onsetThreshold = configuration.speechRMSThreshold
            if let minimum = configuration.minimumSpeechRMSThreshold, let background = s.backgroundRMS {
                // Require a rise above ambient sound, retaining the fixed gate for loud input.
                onsetThreshold = min(onsetThreshold, max(minimum, speechToBackgroundRatio * background))
            }
            let continuationThreshold = onsetThreshold * configuration.continuationRMSMultiplier
            let requiredFrames = max(1, configuration.requiredSpeechFrames)

            if !s.isCapturing {
                s.preRoll.append(contentsOf: samples)
                if s.preRoll.count > configuration.preRollSamples {
                    s.preRoll.removeFirst(s.preRoll.count - configuration.preRollSamples)
                }

                if rms >= onsetThreshold {
                    s.consecutiveSpeechFrames += 1
                    if s.consecutiveSpeechFrames >= requiredFrames {
                        s.isCapturing = true
                        s.speechStartTime = now
                        s.lastSpeechTime = now
                        s.captured = s.preRoll
                        s.preRoll.removeAll(keepingCapacity: true)
                    }
                } else {
                    s.consecutiveSpeechFrames = 0
                    if configuration.minimumSpeechRMSThreshold != nil {
                        // Ease down from the original threshold so a silent startup buffer
                        // doesn't immediately make normal room noise look like speech.
                        let previous = s.backgroundRMS ?? configuration.speechRMSThreshold / speechToBackgroundRatio
                        s.backgroundRMS = previous + 0.3 * (rms - previous)
                    }
                }

                let hitMaxLength = s.isCapturing && s.captured.count >= configuration.maxUtteranceSamples
                return StepResult(capturingSpeech: s.isCapturing, shouldFinalize: hitMaxLength)
            }

            // Actively capturing speech
            s.captured.append(contentsOf: samples)
            if rms >= continuationThreshold {
                s.lastSpeechTime = now
            }

            let silenceElapsed = now.timeIntervalSince(s.lastSpeechTime ?? now)
            let hitSilence = silenceElapsed >= silenceTimeout
            let hitMaxLength = s.captured.count >= configuration.maxUtteranceSamples
            return StepResult(capturingSpeech: true, shouldFinalize: hitSilence || hitMaxLength)
        }
    }

    public func shouldFinalizeOnSilence(silenceTimeout: Double, now: Date = Date()) -> Bool {
        state.withLock { s in
            guard s.isCapturing else { return false }
            let silenceElapsed = now.timeIntervalSince(s.lastSpeechTime ?? now)
            return silenceElapsed >= silenceTimeout || s.captured.count >= configuration.maxUtteranceSamples
        }
    }

    public func drainIfValid(
        minDurationSeconds: Double = 0.35,
        fallbackToPreRoll: Bool = false
    ) -> [Int16]? {
        state.withLock { s in
            defer {
                s.captured.removeAll(keepingCapacity: true)
                s.preRoll.removeAll(keepingCapacity: true)
                s.isCapturing = false
                s.consecutiveSpeechFrames = 0
                s.backgroundRMS = nil
                s.lastSpeechTime = nil
                s.speechStartTime = nil
            }

            let source: [Int16]
            if s.isCapturing {
                source = s.captured
            } else if fallbackToPreRoll {
                source = s.preRoll
            } else {
                return nil
            }

            let minSamples = Int(Double(configuration.sampleRate) * minDurationSeconds)
            guard source.count >= minSamples else { return nil }
            return source
        }
    }

    public var isCurrentlyCapturing: Bool {
        state.withLock { $0.isCapturing }
    }

    public var hasBufferedAudio: Bool {
        state.withLock { s in s.isCapturing ? !s.captured.isEmpty : !s.preRoll.isEmpty }
    }
}

/// Shared PCM16 conversion and RMS helpers for iOS and watchOS capture pipelines.
public enum AudioDSP {
    public static func computeRMS(pcm16 samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        for sample in samples {
            let norm = Float(sample) / 32768.0
            sumSq += norm * norm
        }
        return sqrt(sumSq / Float(samples.count))
    }

    #if canImport(AVFoundation)
    public static func makePCM16MonoFormat(sampleRate: Double = 16_000) -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: true
        )
    }

    public static func computeRawRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameLength {
            let sample = channelData[i]
            sum += sample * sample
        }
        return sqrt(sum / Float(frameLength))
    }

    public static func convertToPCM16Mono(
        _ inputBuffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> [Int16] {
        let ratio = targetFormat.sampleRate / max(1.0, inputBuffer.format.sampleRate)
        let capacity = max(1, AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio + 64))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return []
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil,
              outputBuffer.frameLength > 0,
              let int16Data = outputBuffer.int16ChannelData?[0] else {
            return []
        }
        let count = Int(outputBuffer.frameLength)
        return Array(UnsafeBufferPointer(start: int16Data, count: count))
    }
    #endif
}
