import Foundation
import XCTest
@testable import VelaCore

final class VADAudioCaptureTests: XCTestCase {
    func testPhoneDetectsSoftSpeechAboveRoomNoiseAndFinishesAfterPause() throws {
        let buffer = VADAudioCaptureBuffer(configuration: .iOSDefault)
        let start = Date(timeIntervalSince1970: 1_000)
        func frame(_ amplitude: Int16, at offset: Double) -> VADAudioCaptureBuffer.StepResult {
            let samples = [Int16](repeating: amplitude, count: 1_600)
            return buffer.append(samples: samples, rms: AudioDSP.computeRMS(pcm16: samples),
                                 silenceTimeout: 1, now: start.addingTimeInterval(offset))
        }

        for i in 0..<6 {
            XCTAssertFalse(frame(45, at: Double(i) / 10).capturingSpeech)
        }
        XCTAssertFalse(frame(350, at: 0.6).capturingSpeech)
        XCTAssertTrue(frame(320, at: 0.7).capturingSpeech)
        XCTAssertFalse(frame(300, at: 1.4).shouldFinalize)
        XCTAssertFalse(frame(45, at: 1.9).shouldFinalize)
        XCTAssertTrue(frame(45, at: 2.5).shouldFinalize)
        let recording = try XCTUnwrap(buffer.drainIfValid())
        XCTAssertEqual(recording.first, 45)
        XCTAssertTrue(recording.contains(350))
        XCTAssertTrue(recording.contains(300))
    }

    func testPhoneIgnoresSteadyNoiseAndSingleSpikeAcrossTurns() {
        let buffer = VADAudioCaptureBuffer(configuration: .iOSDefault)
        for level: Float in [0, 0.010, 0.001] {
            _ = buffer.append(samples: [0], rms: 0, silenceTimeout: 1)
            for i in 0..<40 {
                let rms = i == 20 ? 0.1 : level
                let step = buffer.append(samples: [0], rms: rms, silenceTimeout: 1)
                XCTAssertFalse(step.capturingSpeech)
            }
            XCTAssertNil(buffer.drainIfValid(minDurationSeconds: 0))
        }
    }

    func testPhoneCanFinishSpeechInLouderRoom() {
        let buffer = VADAudioCaptureBuffer(configuration: .iOSDefault)
        let start = Date(timeIntervalSince1970: 1_000)
        for rms: Float in [0.018, 0.018, 0.04, 0.04] {
            _ = buffer.append(samples: [0], rms: rms, silenceTimeout: 1, now: start)
        }
        XCTAssertTrue(buffer.isCurrentlyCapturing)
        let pause = buffer.append(samples: [0], rms: 0.018, silenceTimeout: 1, now: start.addingTimeInterval(1.1))
        XCTAssertTrue(pause.shouldFinalize)
    }

    func testSpeechOnsetRequiresConsecutiveLoudFramesAndIncludesPreRoll() {
        let config = VADConfiguration(
            sampleRate: 16_000,
            preRollSamples: 6,
            maxUtteranceSamples: 100,
            speechRMSThreshold: 0.022,
            continuationRMSMultiplier: 1.0,
            requiredSpeechFrames: 2
        )
        let buffer = VADAudioCaptureBuffer(configuration: config)
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Quiet frames fill and trim the pre-roll ring buffer to 6 samples
        let r1 = buffer.append(samples: [1, 2, 3, 4], rms: 0.005, silenceTimeout: 1.0, now: t0)
        XCTAssertFalse(r1.capturingSpeech)
        XCTAssertFalse(r1.shouldFinalize)

        // Single loud frame does not trigger onset when requiredSpeechFrames == 2
        let r2 = buffer.append(samples: [5, 6], rms: 0.05, silenceTimeout: 1.0, now: t0.addingTimeInterval(0.1))
        XCTAssertFalse(r2.capturingSpeech)

        // Quiet frame resets consecutive loud count
        let r3 = buffer.append(samples: [7, 8], rms: 0.005, silenceTimeout: 1.0, now: t0.addingTimeInterval(0.2))
        XCTAssertFalse(r3.capturingSpeech)

        // Two consecutive loud frames trigger capture and include trimmed pre-roll
        let r4 = buffer.append(samples: [9, 10], rms: 0.05, silenceTimeout: 1.0, now: t0.addingTimeInterval(0.3))
        XCTAssertFalse(r4.capturingSpeech)
        let r5 = buffer.append(samples: [11, 12], rms: 0.05, silenceTimeout: 1.0, now: t0.addingTimeInterval(0.4))
        XCTAssertTrue(r5.capturingSpeech)
        XCTAssertFalse(r5.shouldFinalize)
        XCTAssertTrue(buffer.isCurrentlyCapturing)

        let drained = buffer.drainIfValid(minDurationSeconds: 0.0)
        XCTAssertEqual(drained, [7, 8, 9, 10, 11, 12])
        XCTAssertFalse(buffer.isCurrentlyCapturing)
    }

    func testSilenceTimeoutFinalizesCapture() {
        let config = VADConfiguration(
            sampleRate: 16_000,
            preRollSamples: 4_000,
            maxUtteranceSamples: 160_000,
            speechRMSThreshold: 0.022,
            continuationRMSMultiplier: 0.72,
            requiredSpeechFrames: 1
        )
        let buffer = VADAudioCaptureBuffer(configuration: config)
        let t0 = Date(timeIntervalSince1970: 2_000)
        let chunk = [Int16](repeating: 1_000, count: 4_000)

        let onset = buffer.append(samples: chunk, rms: 0.04, silenceTimeout: 1.5, now: t0)
        XCTAssertTrue(onset.capturingSpeech)
        XCTAssertFalse(onset.shouldFinalize)

        // Continuation frame above 0.022 * 0.72 (= 0.01584) refreshes lastSpeechTime
        let cont = buffer.append(samples: chunk, rms: 0.018, silenceTimeout: 1.5, now: t0.addingTimeInterval(1.0))
        XCTAssertFalse(cont.shouldFinalize)

        // Quiet frame 1.0s after continuation does not finalize yet
        let quiet1 = buffer.append(samples: [Int16](repeating: 0, count: 1_000), rms: 0.002, silenceTimeout: 1.5, now: t0.addingTimeInterval(2.0))
        XCTAssertFalse(quiet1.shouldFinalize)
        XCTAssertFalse(buffer.shouldFinalizeOnSilence(silenceTimeout: 1.5, now: t0.addingTimeInterval(2.0)))

        // Quiet frame 1.6s after continuation triggers finalization
        let quiet2 = buffer.append(samples: [Int16](repeating: 0, count: 1_000), rms: 0.002, silenceTimeout: 1.5, now: t0.addingTimeInterval(2.6))
        XCTAssertTrue(quiet2.shouldFinalize)
        XCTAssertTrue(buffer.shouldFinalizeOnSilence(silenceTimeout: 1.5, now: t0.addingTimeInterval(2.6)))

        let drained = buffer.drainIfValid(minDurationSeconds: 0.35)
        XCTAssertEqual(drained?.count, 10_000)
    }

    func testMinimumDurationFilteringAndPreRollFallback() {
        let config = VADConfiguration(
            sampleRate: 16_000,
            preRollSamples: 8_000,
            maxUtteranceSamples: 160_000,
            speechRMSThreshold: 0.022,
            requiredSpeechFrames: 1
        )
        let buffer = VADAudioCaptureBuffer(configuration: config)
        let t0 = Date(timeIntervalSince1970: 3_000)

        // Too short utterance (< 0.35s = 5600 samples) is dropped
        _ = buffer.append(samples: [Int16](repeating: 500, count: 2_000), rms: 0.05, silenceTimeout: 1.0, now: t0)
        XCTAssertNil(buffer.drainIfValid(minDurationSeconds: 0.35))

        // Quiet pre-roll only: rejected without fallback, accepted with fallback when long enough
        _ = buffer.append(samples: [Int16](repeating: 100, count: 4_500), rms: 0.005, silenceTimeout: 1.0, now: t0)
        XCTAssertTrue(buffer.hasBufferedAudio)
        XCTAssertNil(buffer.drainIfValid(minDurationSeconds: 0.25, fallbackToPreRoll: false))

        _ = buffer.append(samples: [Int16](repeating: 100, count: 4_500), rms: 0.005, silenceTimeout: 1.0, now: t0)
        let fallback = buffer.drainIfValid(minDurationSeconds: 0.25, fallbackToPreRoll: true)
        XCTAssertEqual(fallback?.count, 4_500)
    }

    func testMaxUtteranceLengthCapTriggersFinalization() {
        let config = VADConfiguration(
            sampleRate: 16_000,
            preRollSamples: 4_000,
            maxUtteranceSamples: 8_000,
            speechRMSThreshold: 0.022,
            requiredSpeechFrames: 1
        )
        let buffer = VADAudioCaptureBuffer(configuration: config)
        let t0 = Date(timeIntervalSince1970: 4_000)
        let chunk = [Int16](repeating: 2_000, count: 4_000)

        let step1 = buffer.append(samples: chunk, rms: 0.05, silenceTimeout: 2.0, now: t0)
        XCTAssertTrue(step1.capturingSpeech)
        XCTAssertFalse(step1.shouldFinalize)

        // Continuous loud speech hits maxUtteranceSamples (8000) and forces finalization
        let step2 = buffer.append(samples: chunk, rms: 0.05, silenceTimeout: 2.0, now: t0.addingTimeInterval(0.25))
        XCTAssertTrue(step2.capturingSpeech)
        XCTAssertTrue(step2.shouldFinalize)

        let drained = buffer.drainIfValid(minDurationSeconds: 0.35)
        XCTAssertEqual(drained?.count, 8_000)
    }

    func testComputeRMSForPCM16Samples() {
        XCTAssertEqual(AudioDSP.computeRMS(pcm16: []), 0)
        XCTAssertEqual(AudioDSP.computeRMS(pcm16: [0, 0, 0, 0]), 0)
        let constantHalfScale = [Int16](repeating: 16_384, count: 100)
        XCTAssertEqual(AudioDSP.computeRMS(pcm16: constantHalfScale), 0.5, accuracy: 0.001)
    }
}
