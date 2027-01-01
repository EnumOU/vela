import AVFoundation
import Foundation
import VelaCore

enum WatchAudioError: Error {
    case audioUnavailable(Error)
    case noMicrophone
    case formatConfigurationFailed
    case micStartFailed(Error)
}

/// Compact watchOS audio engine for 16 kHz mono PCM16 voice capture with on-device VAD
/// and playback of OpenAI `gpt-audio-1.5` MP3 replies (with AVSpeechSynthesizer fallback).
@MainActor
final class WatchAudioEngine: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isSpeaking: Bool = false
    @Published private(set) var micLevel: Float = 0

    var onRecordingFinished: ((Data) -> Void)?
    var onError: ((WatchAudioError) -> Void)?
    var onMissingSystemVoice: ((VoiceLanguage) -> Void)?

    private var reportedMissingVoiceLanguages: Set<VoiceLanguage> = []

    private var engine: AVAudioEngine?
    private var synthesizer: AVSpeechSynthesizer?
    private var audioPlayer: AVAudioPlayer?
    private var tempPlaybackURL: URL?
    private var playbackID = UUID()
    private var recordingID = UUID()
    private var currentUtterance: AVSpeechUtterance?
    private var playbackCompletion: (() -> Void)?
    // Mutated only on @MainActor; removed in deinit when no concurrent access is possible.
    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?

    private var vadBuffer = VADAudioCaptureBuffer(configuration: .watchDefault)
    private var recordingStartTime: Date = .distantPast
    private var silenceTimer: Timer?

    private let silenceTimeoutSeconds: TimeInterval = 1.5
    private let maxRecordingSeconds: TimeInterval = 22.0

    override init() {
        super.init()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                if type == .ended {
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    guard self.isSpeaking, let player = self.audioPlayer, !player.isPlaying else { return }
                    if options.contains(.shouldResume) {
                        try? AVAudioSession.sharedInstance().setActive(true)
                        if player.play() { return }
                    }
                    self.finishPlayback()
                }
            }
        }
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
    }

    var hasMicrophonePermission: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { @Sendable granted in
                continuation.resume(returning: granted)
            }
        }
    }

    func startRecording() {
        stopSpeaking()
        stopRecordingInternal(emitAudio: false)

        let session = AVAudioSession.sharedInstance()
        do {
            if #available(watchOS 11.0, *) {
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
            } else {
                try session.setCategory(.playAndRecord, mode: .default, options: [])
            }
            try session.setActive(true)
        } catch {
            let ns = error as NSError
            Log.voice.error("Watch audio session failed domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            onError?(.audioUnavailable(error))
            return
        }

        let audioEngine: AVAudioEngine
        if let existing = engine {
            audioEngine = existing
        } else {
            audioEngine = AVAudioEngine()
            engine = audioEngine
        }

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            onError?(.noMicrophone)
            return
        }

        guard let targetFormat = AudioDSP.makePCM16MonoFormat(sampleRate: Double(VADConfiguration.watchDefault.sampleRate)),
              let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            onError?(.formatConfigurationFailed)
            return
        }

        let buffer = VADAudioCaptureBuffer(configuration: .watchDefault)
        vadBuffer = buffer
        recordingStartTime = Date()
        isRecording = true

        inputNode.removeTap(onBus: 0)
        let capture = recordingID
        let silenceTimeout = silenceTimeoutSeconds
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { @Sendable [weak self] pcmBuffer, _ in
            let chunk = AudioDSP.convertToPCM16Mono(pcmBuffer, using: converter, targetFormat: targetFormat)
            guard !chunk.isEmpty else { return }
            let rms = AudioDSP.computeRMS(pcm16: chunk)
            let displayLevel = min(1.0, max(0.0, (rms - 0.006) * 8.5))
            let step = buffer.append(samples: chunk, rms: rms, silenceTimeout: silenceTimeout)

            Task { @MainActor [weak self] in
                guard let self, self.recordingID == capture, self.isRecording else { return }
                self.micLevel = displayLevel
                if step.shouldFinalize {
                    self.stopRecordingInternal(emitAudio: true)
                }
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            let ns = error as NSError
            Log.voice.error("Watch audio engine start failed domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            inputNode.removeTap(onBus: 0)
            isRecording = false
            onError?(.micStartFailed(error))
            return
        }

        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateSilenceTimeout()
            }
        }
    }

    func finishRecordingNow() {
        stopRecordingInternal(emitAudio: true)
    }

    func cancelRecording() {
        stopRecordingInternal(emitAudio: false)
    }

    func playReply(mp3Data: Data?, fallbackText: String, language: VoiceLanguage, completion: @escaping () -> Void) {
        stopRecordingInternal(emitAudio: false)
        stopSpeaking()
        playbackCompletion = completion
        let attempt = playbackID

        let session = AVAudioSession.sharedInstance()
        do {
            // Policy `.default` (NOT `.longFormAudio`) allows output through the built-in Watch speaker
            // as well as paired AirPods without forcing a Bluetooth route picker.
            try session.setCategory(.playback, mode: .default, policy: .default, options: [])
        } catch {
            // Continue and still try activating the session
        }

        // watchOS recommends asynchronous session.activate(options:) for reliable speaker routing.
        session.activate(options: []) { [weak self] activated, _ in
            Task { @MainActor [weak self] in
                guard let self, attempt == self.playbackID else { return }
                if !activated {
                    try? session.setActive(true)
                }
                self.beginPlaybackAfterActivation(mp3Data: mp3Data, fallbackText: fallbackText, language: language)
            }
        }
    }

    private func beginPlaybackAfterActivation(mp3Data: Data?, fallbackText: String, language: VoiceLanguage) {
        if let mp3Data, !mp3Data.isEmpty {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("vela-watch-play-\(UUID().uuidString).mp3")
            do {
                try mp3Data.write(to: tempURL, options: .atomic)
                tempPlaybackURL = tempURL
                let player = try AVAudioPlayer(contentsOf: tempURL)
                player.delegate = self
                player.volume = 1.0
                player.prepareToPlay()
                audioPlayer = player
                isSpeaking = true
                if player.play() { return }
                audioPlayer = nil
                cleanupTempPlaybackFile()
            } catch {
                // Fall back to system speech if AVAudioPlayer cannot play the MP3
                cleanupTempPlaybackFile()
            }
        }

        let clean = SpeechTextCleaner.cleanForSpeech(fallbackText, language: language)
        guard !clean.isEmpty else {
            finishPlayback()
            return
        }
        guard let voice = AVSpeechSynthesisVoice(language: language.rawValue) else {
            if reportedMissingVoiceLanguages.insert(language).inserted {
                onMissingSystemVoice?(language)
            }
            finishPlayback()
            return
        }
        let synth: AVSpeechSynthesizer
        if let existing = synthesizer {
            synth = existing
        } else {
            synth = AVSpeechSynthesizer()
            synth.delegate = self
            synthesizer = synth
        }
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.volume = 1.0
        isSpeaking = true
        currentUtterance = utterance
        synth.speak(utterance)
    }

    func stopSpeaking() {
        playbackID = UUID()
        currentUtterance = nil
        audioPlayer?.stop()
        audioPlayer = nil
        cleanupTempPlaybackFile()
        if let synthesizer, synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
        playbackCompletion = nil
    }

    private func cleanupTempPlaybackFile() {
        if let url = tempPlaybackURL {
            try? FileManager.default.removeItem(at: url)
            tempPlaybackURL = nil
        }
    }

    // MARK: - Internal Capture Helpers

    private func evaluateSilenceTimeout() {
        guard isRecording else { return }
        let now = Date()
        if now.timeIntervalSince(recordingStartTime) >= maxRecordingSeconds {
            stopRecordingInternal(emitAudio: vadBuffer.hasBufferedAudio)
            return
        }
        if vadBuffer.shouldFinalizeOnSilence(silenceTimeout: silenceTimeoutSeconds, now: now) {
            stopRecordingInternal(emitAudio: true)
        }
    }

    private func stopRecordingInternal(emitAudio: Bool) {
        silenceTimer?.invalidate()
        silenceTimer = nil

        if let engine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
        }

        recordingID = UUID()
        let wasRecording = isRecording
        isRecording = false
        micLevel = 0
        if wasRecording {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        guard wasRecording, emitAudio else {
            vadBuffer.reset()
            return
        }

        // Require at least ~0.25s of audio
        guard let captured = vadBuffer.drainIfValid(minDurationSeconds: 0.25, fallbackToPreRoll: true) else {
            return
        }
        let wav = WAVEncoder.encodePCM16Mono(samples: captured, sampleRate: vadBuffer.configuration.sampleRate)
        onRecordingFinished?(wav)
    }

    private func finishPlayback() {
        let cb = playbackCompletion
        playbackCompletion = nil
        audioPlayer = nil
        cleanupTempPlaybackFile()
        isSpeaking = false
        cb?()
    }

    // MARK: - Delegates

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor in
            guard self.audioPlayer.map(ObjectIdentifier.init) == playerID else { return }
            self.finishPlayback()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor in
            guard self.audioPlayer.map(ObjectIdentifier.init) == playerID else { return }
            self.finishPlayback()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.currentUtterance.map(ObjectIdentifier.init) == utteranceID else { return }
            self.currentUtterance = nil
            self.finishPlayback()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.currentUtterance.map(ObjectIdentifier.init) == utteranceID else { return }
            self.currentUtterance = nil
            self.finishPlayback()
        }
    }
}
