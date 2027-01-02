import AVFoundation
import Foundation
import os
import Speech
import UIKit
import VelaCore

public enum AppleSpeechTranscriptionError: LocalizedError, Sendable {
    case permissionDenied(estonian: Bool)
    case restricted(estonian: Bool)
    case recognizerUnavailable(language: VoiceLanguage)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let et):
            return et
                ? "Luba iPhone’i seadetes Velale kõnetuvastus."
                : "Allow Speech Recognition for Vela in iPhone Settings."
        case .restricted(let et):
            return et
                ? "Kõnetuvastus on selles iPhone’is piiratud."
                : "Speech recognition is restricted on this iPhone."
        case .recognizerUnavailable(let language):
            return language == .estonian
                ? "Apple’i kõnetuvastus pole keele \(language.displayName) jaoks saadaval. Lisa seadetes OpenAI API võti."
                : "Apple Speech recognition is unavailable for \(language.displayName). Add an OpenAI API key in Settings."
        }
    }
}

/// Thread-safe bridge between `SFSpeechRecognitionTask` callbacks and structured concurrency.
/// `@unchecked Sendable`: all mutable state (including the non-Sendable `SFSpeechRecognitionTask`)
/// is synchronized exclusively through `lock`.
private final class URLRecognitionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?
    private var continuation: CheckedContinuation<String, Error>?
    private var finished = false
    private var cancelled = false
    private var bestText = ""

    func install(continuation: CheckedContinuation<String, Error>, task: SFSpeechRecognitionTask) {
        lock.lock()
        if cancelled {
            finished = true
            lock.unlock()
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        self.task = task
        lock.unlock()
    }

    func updateBest(_ text: String) {
        lock.lock()
        if !text.isEmpty { bestText = text }
        lock.unlock()
    }

    func finish(with result: Result<String, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        task = nil
        let fallback = bestText
        lock.unlock()

        guard let cont else { return }
        switch result {
        case .success(let text):
            cont.resume(returning: text.isEmpty ? fallback : text)
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        task = nil
        let cont: CheckedContinuation<String, Error>?
        if !finished {
            finished = true
            cont = continuation
            continuation = nil
        } else {
            cont = nil
        }
        lock.unlock()

        t?.cancel()
        cont?.resume(throwing: CancellationError())
    }
}

public protocol AudioSessionControlling: AnyObject {
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

public final class SystemAudioSessionController: AudioSessionControlling {
    public init() {}

    public func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        try AVAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
    }

    public func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        try AVAudioSession.sharedInstance().setActive(active, options: options)
    }
}

public enum SpeechEngineError: Error {
    case noMicrophone
    case recognizerUnavailable(VoiceLanguage)
    case missingAppleVoice(VoiceLanguage)
    case missingAPIKeyForVoice
    case audioConverterFailed
    case audioSession(Error)
    case microphoneStartFailed(Error)
    case speechRecognition(Error)
    case transcription(Error)
    case playback(Error)

    /// True when the hands-free voice loop can retry listening after a brief pause.
    public var isRecoverable: Bool {
        switch self {
        case .noMicrophone, .recognizerUnavailable:
            return false
        case .missingAppleVoice, .missingAPIKeyForVoice, .audioConverterFailed,
             .audioSession, .microphoneStartFailed, .speechRecognition,
             .transcription, .playback:
            return true
        }
    }

    public func localizedMessage(language: VoiceLanguage) -> String {
        switch self {
        case .noMicrophone:
            return L10n.string("No microphone detected. Tap to retry.", language: language)
        case .recognizerUnavailable(let lang):
            return L10n.string(
                "Apple Speech recognition is unavailable for \(lang.displayName). Add an OpenAI API key in Settings.",
                language: language
            )
        case .missingAppleVoice(let lang):
            return L10n.string(
                "No Apple voice is available for \(lang.displayName). Replies are shown as text. Add an OpenAI API key in Settings for spoken replies.",
                language: language
            )
        case .missingAPIKeyForVoice:
            return L10n.string(
                "Add your OpenAI API key in Settings to use OpenAI voice (falling back to Apple voice).",
                language: language
            )
        case .audioConverterFailed:
            return L10n.string("Could not initialize audio converter for microphone input.", language: language)
        case .audioSession(let error):
            return L10n.string("Audio session error: \(error.localizedDescription)", language: language)
        case .microphoneStartFailed(let error):
            return L10n.string("Could not start microphone: \(error.localizedDescription)", language: language)
        case .speechRecognition(let error):
            return error.localizedDescription
        case .transcription(let error):
            return L10n.string("Transcription error: \(error.localizedDescription)", language: language)
        case .playback(let error):
            return L10n.string("OpenAI voice error: \(error.localizedDescription)", language: language)
        }
    }
}

public enum VoiceEngineState: Equatable {
    case idle
    case listening
    case transcribing
    case processing
    case speaking
    case error(String)
}

/// Serialize the last audio callback with endAudio, discarding any late buffers.
final class AppleSpeechInput: Sendable {
    private let request: OSAllocatedUnfairLock<SFSpeechAudioBufferRecognitionRequest?>

    init(_ request: SFSpeechAudioBufferRecognitionRequest) {
        self.request = OSAllocatedUnfairLock(uncheckedState: request)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        // The borrowed PCM buffer stays on this thread for the synchronous append.
        request.withLockUnchecked { $0?.append(buffer) }
    }

    func endAudio() {
        request.withLock {
            $0?.endAudio()
            $0 = nil
        }
    }
}

/// AVFAudio invokes taps on its own queue. Keep their entry points independent
/// of SpeechEngine's main actor, even when installed from a main-actor method.
enum MicrophoneTap {
    typealias Handler = @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void

    static func dictation(
        converter: AVAudioConverter, targetFormat: AVAudioFormat,
        buffer: VADAudioCaptureBuffer, silenceTimeout: Double,
        update: @escaping @MainActor @Sendable (Float, VADAudioCaptureBuffer.StepResult) -> Void
    ) -> Handler {
        { pcm, _ in
            let samples = AudioDSP.convertToPCM16Mono(pcm, using: converter, targetFormat: targetFormat)
            guard !samples.isEmpty else { return }
            // Measure the actual recording, including routes without Float32 channel data.
            let rms = AudioDSP.computeRMS(pcm16: samples)
            let step = buffer.append(samples: samples, rms: rms, silenceTimeout: silenceTimeout)
            Task { @MainActor in update(min(1, rms * 5), step) }
        }
    }

    static func appleSpeech(
        input: AppleSpeechInput, update: @escaping @MainActor @Sendable (Float) -> Void
    ) -> Handler {
        { pcm, _ in
            input.append(pcm)
            let rms = AudioDSP.computeRawRMS(buffer: pcm)
            Task { @MainActor in update(min(1, rms * 5)) }
        }
    }

    static func interruption(
        ready: TimeInterval, observe: @escaping @MainActor @Sendable (AVAudioPCMBuffer, Float) -> Void
    ) -> Handler {
        { pcm, _ in
            guard ProcessInfo.processInfo.systemUptime >= ready else { return }
            let rms = AudioDSP.computeRawRMS(buffer: pcm)
            // NSCopying doesn't express ownership transfer. Only the main actor uses this independent copy.
            nonisolated(unsafe) let copy = pcm.copy() as? AVAudioPCMBuffer
            Task { @MainActor in
                if let copy { observe(copy, rms) }
            }
        }
    }
}

/// Manages iOS audio session, hands-free VAD + OpenAI `gpt-transcribe` STT (with Apple Speech fallback),
/// live mic amplitude metering, barge-in detection, and OpenAI `gpt-audio-1.5` TTS (with Apple TTS fallback).
@MainActor
public final class SpeechEngine: NSObject, ObservableObject {
    @Published public private(set) var micLevel: Float = 0
    @Published public private(set) var partialTranscript: String = ""
    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var isCapturingSpeech: Bool = false
    @Published public private(set) var isSpeaking: Bool = false

    public var onTranscriptionStarted: (() -> Void)?
    public var onUtteranceFinished: ((String) -> Void)?
    public var onBargeInDetected: (() -> Void)?
    public var onError: ((SpeechEngineError) -> Void)?
    public var onInterruptionBegan: (() -> Void)?
    public var onInterruptionEnded: ((Bool) -> Void)?
    public var onRouteOrConfigurationChanged: (() -> Void)?

    private var audioEngine = AVAudioEngine()
    private let audioSession: AudioSessionControlling
    private let notificationCenter: NotificationCenter
    private let openAIAudio = OpenAIAudioClient()
    private var vadBuffer = VADAudioCaptureBuffer()
    // Mutated only on @MainActor; removed in deinit when no concurrent access is possible.
    nonisolated(unsafe) private var sessionObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var engineConfigurationObserver: NSObjectProtocol?
    private(set) var isAudioSessionActive = false

    // Apple Speech fallback state
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionInput: AppleSpeechInput?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var hasHeardSpeechInTurn: Bool = false

    // Playback & async tasks
    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var ttsTask: Task<Void, Never>?
    private var transcribeTask: Task<Void, Never>?
    private var speakCompletion: (() -> Void)?

    // Active turn config
    private var activeSettings: VoiceAppSettings = VoiceAppSettings()
    private var activeAPIKey: String?
    private var activePromptHints: [String] = []
    private var usingOpenAISTT: Bool = false
    private var captureID = UUID()
    private var playbackID = UUID()
    private var currentUtterance: AVSpeechUtterance?
    private var allowInterruption = false
    private var monitoringPlayback = false
    private var interruptionAudio: [AVAudioPCMBuffer] = []
    private var loudSeconds = 0.0
    private var reportedMissingAppleVoiceLanguages: Set<VoiceLanguage> = []

    var appleRecognitionSupportChecker: (VoiceLanguage) -> Bool = SpeechEngine.supportsAppleSpeechRecognition
    var appleSynthesisSupportChecker: (VoiceLanguage) -> Bool = SpeechEngine.supportsAppleSpeechSynthesis

    nonisolated public static func supportsAppleSpeechRecognition(for language: VoiceLanguage) -> Bool {
        let target = language.rawValue.replacingOccurrences(of: "_", with: "-").lowercased()
        let langCode = String(target.prefix(while: { $0 != "-" }))
        return SFSpeechRecognizer.supportedLocales().contains { locale in
            let id = locale.identifier.replacingOccurrences(of: "_", with: "-").lowercased()
            return id == target || locale.language.languageCode?.identifier.lowercased() == langCode
        }
    }

    nonisolated public static func supportsAppleSpeechSynthesis(for language: VoiceLanguage) -> Bool {
        let target = language.rawValue.replacingOccurrences(of: "_", with: "-").lowercased()
        let langCode = String(target.prefix(while: { $0 != "-" }))
        return AVSpeechSynthesisVoice.speechVoices().contains { voice in
            let voiceLang = voice.language.replacingOccurrences(of: "_", with: "-").lowercased()
            return voiceLang == target || voiceLang.hasPrefix("\(langCode)-") || voiceLang == langCode
        }
    }

    public func supportsAppleRecognition(for language: VoiceLanguage) -> Bool {
        appleRecognitionSupportChecker(language)
    }

    public func supportsAppleSynthesis(for language: VoiceLanguage) -> Bool {
        appleSynthesisSupportChecker(language)
    }

    public init(
        audioSession: AudioSessionControlling = SystemAudioSessionController(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.audioSession = audioSession
        self.notificationCenter = notificationCenter
        super.init()
        synthesizer.delegate = self
        installAudioObservers()
    }

    deinit {
        for observer in sessionObservers {
            notificationCenter.removeObserver(observer)
        }
        if let engineConfigurationObserver {
            notificationCenter.removeObserver(engineConfigurationObserver)
        }
    }

    private func installAudioObservers() {
        let interruption = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                self.handleAudioInterruption(type: type, options: AVAudioSession.InterruptionOptions(rawValue: optionsRaw))
            }
        }
        let routeChange = notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
                self.handleRouteChange(reason: reason)
            }
        }
        let mediaReset = notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesReset()
            }
        }
        sessionObservers = [interruption, routeChange, mediaReset]
        installEngineConfigurationObserver()
    }

    private func installEngineConfigurationObserver() {
        if let existing = engineConfigurationObserver {
            notificationCenter.removeObserver(existing)
        }
        engineConfigurationObserver = notificationCenter.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleEngineConfigurationChange()
            }
        }
    }

    func handleAudioInterruption(type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions) {
        switch type {
        case .began:
            let wasActive = isRecording || isSpeaking || monitoringPlayback
            Log.voice.info("Audio interruption began wasActive=\(wasActive, privacy: .public)")
            stopListening()
            stopSpeaking()
            isAudioSessionActive = false
            if wasActive || onInterruptionBegan != nil {
                onInterruptionBegan?()
            }
        case .ended:
            let shouldResume = options.contains(.shouldResume)
            Log.voice.info("Audio interruption ended shouldResume=\(shouldResume, privacy: .public)")
            onInterruptionEnded?(shouldResume)
        @unknown default:
            break
        }
    }

    func handleRouteChange(reason: AVAudioSession.RouteChangeReason) {
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .categoryChange,
             .override, .wakeFromSleep, .routeConfigurationChange:
            if monitoringPlayback {
                stopInterruptionMonitor()
            }
            if isRecording {
                stopListening()
                onRouteOrConfigurationChanged?()
            }
        default:
            break
        }
    }

    func handleEngineConfigurationChange() {
        if monitoringPlayback {
            stopInterruptionMonitor()
        }
        if isRecording {
            stopListening()
            onRouteOrConfigurationChanged?()
        }
    }

    func handleMediaServicesReset() {
        let wasActive = isRecording || isSpeaking || monitoringPlayback
        stopListening()
        stopSpeaking()
        isAudioSessionActive = false
        audioEngine = AVAudioEngine()
        installEngineConfigurationObserver()
        if wasActive {
            onInterruptionBegan?()
        }
    }

    public func requestPermissions(needsAppleSpeech: Bool) async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        guard needsAppleSpeech else { return true }
        let speechOK = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status == .authorized)
            }
        }
        return speechOK
    }

    var speechRestricted: Bool {
        AVAudioApplication.shared.recordPermission == .granted && SFSpeechRecognizer.authorizationStatus() == .restricted
    }

    func permissionDeniedMessage(language: VoiceLanguage) -> String {
        if AVAudioApplication.shared.recordPermission != .granted {
            return L10n.string("Allow microphone access in Settings to use Voice Mode.", language: language)
        }
        if speechRestricted {
            return L10n.string("Speech recognition is restricted on this device.", language: language)
        }
        return L10n.string("Allow speech recognition in Settings to transcribe your voice.", language: language)
    }

    /// Transcribes a recorded WAV buffer on iPhone using native Apple Speech
    /// (used for Apple Watch audio when Apple Speech is selected or no OpenAI key is set).
    public func transcribeWAV(_ wavData: Data, language: VoiceLanguage) async throws -> String {
        let et = language == .estonian
        var status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined && UIApplication.shared.applicationState == .active {
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable grantedStatus in
                    continuation.resume(returning: grantedStatus)
                }
            }
        }
        switch status {
        case .authorized:
            break
        case .restricted:
            throw AppleSpeechTranscriptionError.restricted(estonian: et)
        case .denied, .notDetermined:
            throw AppleSpeechTranscriptionError.permissionDenied(estonian: et)
        @unknown default:
            throw AppleSpeechTranscriptionError.permissionDenied(estonian: et)
        }

        guard supportsAppleRecognition(for: language),
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue)),
              recognizer.isAvailable else {
            throw AppleSpeechTranscriptionError.recognizerUnavailable(language: language)
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-watch-\(UUID().uuidString).wav")
        try wavData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let request = SFSpeechURLRecognitionRequest(url: tempURL)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let box = URLRecognitionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = recognizer.recognitionTask(with: request) { @Sendable result, error in
                    if let result {
                        let text = result.bestTranscription.formattedString
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        box.updateBest(text)
                        if result.isFinal {
                            box.finish(with: .success(text))
                        }
                    }
                    if let error {
                        let ns = error as NSError
                        if ns.code == 216 || ns.code == 1110 {
                            box.finish(with: .success(""))
                        } else {
                            box.finish(with: .failure(error))
                        }
                    }
                }
                box.install(continuation: continuation, task: task)
            }
        } onCancel: {
            box.cancel()
        }
    }

    public func configureAudioSession(forPlayback: Bool = false) throws {
        try audioSession.setCategory(
            .playAndRecord,
            mode: forPlayback ? .spokenAudio : .default,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
        )
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        isAudioSessionActive = true
    }

    public func deactivateAudioSession() {
        guard !isRecording, !isSpeaking, !monitoringPlayback else { return }
        do {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            let ns = error as NSError
            Log.voice.warning("Failed to deactivate audio session domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
        }
        isAudioSessionActive = false
    }

    public func startListening(
        settings: VoiceAppSettings,
        openAIAPIKey: String?,
        promptHints: [String]
    ) {
        let preRoll = interruptionAudio
        interruptionAudio.removeAll()
        stopListening()
        activeSettings = settings
        activeAPIKey = openAIAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        activePromptHints = promptHints
        partialTranscript = ""
        hasHeardSpeechInTurn = false
        isCapturingSpeech = false
        vadBuffer.reset()

        do {
            if preRoll.isEmpty {
                try configureAudioSession()
            }
        } catch {
            onError?(.audioSession(error))
            return
        }

        let hasKey = !(activeAPIKey?.isEmpty ?? true)
        usingOpenAISTT = (settings.sttEngine == .openAI && hasKey)

        if usingOpenAISTT {
            startOpenAIVADListening(silenceTimeout: max(0.8, min(4.0, settings.silenceTimeoutSeconds)), preRoll: preRoll)
        } else {
            startAppleSpeechListening(
                language: settings.language,
                silenceTimeout: max(0.8, min(4.0, settings.silenceTimeoutSeconds)), preRoll: preRoll
            )
        }
    }

    /// Lets the user tap the orb while speaking to send immediately without waiting for silence.
    public func finishCurrentUtteranceNow() {
        guard isRecording else { return }
        if usingOpenAISTT {
            if vadBuffer.isCurrentlyCapturing {
                finalizeOpenAIVADUtterance()
            }
        } else if hasHeardSpeechInTurn {
            finalizeAppleUtterance()
        }
    }

    public func stopListening() {
        captureID = UUID()
        silenceTimer?.invalidate()
        silenceTimer = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        if isRecording {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionInput?.endAudio()
        recognitionInput = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        vadBuffer.reset()
        isRecording = false
        isCapturingSpeech = false
        micLevel = 0
    }

    public func speak(
        text: String,
        settings: VoiceAppSettings,
        openAIAPIKey: String?,
        allowInterruption: Bool = false,
        completion: @escaping () -> Void
    ) {
        let cleaned = SpeechTextCleaner.cleanForSpeech(text, language: settings.language)
        guard !cleaned.isEmpty else {
            completion()
            return
        }

        stopSpeaking()
        self.allowInterruption = allowInterruption
        speakCompletion = completion
        isSpeaking = true

        if settings.ttsEngine == .openAI {
            let trimmedKey = openAIAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedKey.isEmpty {
                onError?(.missingAPIKeyForVoice)
                speakWithAppleTTS(text: cleaned, language: settings.language)
                return
            }

            ttsTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.speakWithOpenAI(text: cleaned, apiKey: trimmedKey, settings: settings)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled {
                        self.onError?(.playback(error))
                        self.speakWithAppleTTS(text: cleaned, language: settings.language)
                    }
                }
            }
            return
        }

        speakWithAppleTTS(text: cleaned, language: settings.language)
    }

    public func stopSpeaking() {
        playbackID = UUID()
        stopInterruptionMonitor()
        currentUtterance = nil
        allowInterruption = false
        ttsTask?.cancel()
        ttsTask = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if let player = audioPlayer, player.isPlaying {
            player.stop()
        }
        audioPlayer = nil
        isSpeaking = false
        speakCompletion = nil
    }

    public func testOpenAITTS(
        settings: VoiceAppSettings,
        apiKey: String
    ) async throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OpenAIAudioError.missingAPIKey
        }
        let sample = L10n.string("Hey! Vela is now speaking with OpenAI gpt-audio-1.5.", language: settings.language)
        stopSpeaking()
        speakCompletion = { [weak self] in
            self?.deactivateAudioSession()
        }
        isSpeaking = true
        let id = playbackID
        do {
            try await speakWithOpenAI(text: sample, apiKey: trimmed, settings: settings)
        } catch {
            if id == playbackID {
                stopSpeaking()
                deactivateAudioSession()
            }
            throw error
        }
    }

    // MARK: - OpenAI VAD + gpt-transcribe Listening

    private func startOpenAIVADListening(silenceTimeout: Double, preRoll: [AVAudioPCMBuffer] = []) {
        captureID = UUID()
        let id = captureID
        let inputNode = audioEngine.inputNode
        guard let tapFormat = validInputFormat(for: inputNode) else {
            onError?(.noMicrophone)
            stopListening()
            return
        }

        guard let targetFormat = AudioDSP.makePCM16MonoFormat(),
              let converter = AVAudioConverter(from: tapFormat, to: targetFormat) else {
            onError?(.audioConverterFailed)
            stopListening()
            return
        }

        // A final callback from an old tap must not append to the new turn.
        let buffer = VADAudioCaptureBuffer(configuration: .iOSDefault)
        vadBuffer = buffer
        for pcm in preRoll where pcm.format == tapFormat {
            let samples = AudioDSP.convertToPCM16Mono(pcm, using: converter, targetFormat: targetFormat)
            guard !samples.isEmpty else { continue }
            _ = buffer.append(samples: samples, rms: AudioDSP.computeRMS(pcm16: samples), silenceTimeout: silenceTimeout)
        }
        inputNode.removeTap(onBus: 0)
        let tap = MicrophoneTap.dictation(
            converter: converter, targetFormat: targetFormat, buffer: buffer, silenceTimeout: silenceTimeout
        ) { [weak self] displayLevel, step in
            guard let self, self.captureID == id, self.isRecording else { return }
            self.micLevel = displayLevel
            if self.isCapturingSpeech != step.capturingSpeech {
                self.isCapturingSpeech = step.capturingSpeech
            }
            if step.shouldFinalize && self.isRecording {
                self.finalizeOpenAIVADUtterance()
            }
        }
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: tapFormat, block: tap)

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isRecording = true
        } catch {
            let ns = error as NSError
            Log.voice.error("Audio engine start failed (OpenAI VAD) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            inputNode.removeTap(onBus: 0)
            onError?(.microphoneStartFailed(error))
            stopListening()
        }
    }

    private func finalizeOpenAIVADUtterance() {
        guard isRecording else { return }
        let samples = vadBuffer.drainIfValid(minDurationSeconds: 0.35)
        captureID = UUID()
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        isRecording = false
        isCapturingSpeech = false
        micLevel = 0

        guard let samples, !samples.isEmpty, let apiKey = activeAPIKey, !apiKey.isEmpty else {
            // Brief click or noise — resume listening quietly
            startOpenAIVADListening(silenceTimeout: max(0.8, min(4.0, activeSettings.silenceTimeoutSeconds)))
            return
        }

        let wavData = WAVEncoder.encodePCM16Mono(samples: samples, sampleRate: 16_000)
        let settings = activeSettings
        let hints = activePromptHints
        let audioClient = openAIAudio

        onTranscriptionStarted?()

        transcribeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let transcript = try await audioClient.transcribe(
                    wavData: wavData,
                    apiKey: apiKey,
                    settings: settings,
                    promptHints: hints
                )
                guard !Task.isCancelled else { return }
                let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty {
                    // Empty / silence audio — go right back to listening
                    self.onUtteranceFinished?("")
                } else {
                    self.onUtteranceFinished?(cleaned)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    self.onError?(.transcription(error))
                }
            }
        }
    }

    // MARK: - Apple Speech Fallback Listening

    private func startAppleSpeechListening(language: VoiceLanguage, silenceTimeout: Double, preRoll: [AVAudioPCMBuffer]) {
        let id = captureID
        guard supportsAppleRecognition(for: language),
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue)),
              recognizer.isAvailable else {
            onError?(.recognizerUnavailable(language))
            stopListening()
            return
        }
        speechRecognizer = recognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let input = AppleSpeechInput(request)
        recognitionInput = input

        let inputNode = audioEngine.inputNode
        guard let tapFormat = validInputFormat(for: inputNode) else {
            onError?(.noMicrophone)
            stopListening()
            return
        }

        for pcm in preRoll where pcm.format == tapFormat { input.append(pcm) }
        inputNode.removeTap(onBus: 0)
        let tap = MicrophoneTap.appleSpeech(input: input) { [weak self] displayLevel in
            guard let self, self.captureID == id, self.isRecording else { return }
            self.micLevel = displayLevel
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: tapFormat, block: tap)

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isRecording = true
        } catch {
            let ns = error as NSError
            Log.voice.error("Audio engine start failed (Apple Speech) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            inputNode.removeTap(onBus: 0)
            onError?(.microphoneStartFailed(error))
            stopListening()
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            let isFinal = result?.isFinal == true
            Task { @MainActor [weak self] in
                guard let self, self.captureID == id, self.isRecording else { return }
                if let text {
                    if !text.isEmpty {
                        self.partialTranscript = text
                        self.hasHeardSpeechInTurn = true
                        self.isCapturingSpeech = true
                        self.resetAppleSilenceTimer(timeout: silenceTimeout)
                    }
                    if isFinal {
                        self.finalizeAppleUtterance()
                    }
                }
                if let error, self.isRecording {
                    let ns = error as NSError
                    self.stopListening()
                    if ns.code == 216 || ns.code == 1110 {
                        self.onUtteranceFinished?("")
                    } else {
                        self.onError?(.speechRecognition(error))
                    }
                }
            }
        }
    }

    private func resetAppleSilenceTimer(timeout: Double) {
        silenceTimer?.invalidate()
        let id = captureID
        silenceTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.captureID == id else { return }
                self.finalizeAppleUtterance()
            }
        }
    }

    private func finalizeAppleUtterance() {
        guard isRecording else { return }
        let finalTranscript = partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        stopListening()
        partialTranscript = ""
        onUtteranceFinished?(finalTranscript)
    }

    // MARK: - Playback Helpers

    private func speakWithAppleTTS(text: String, language: VoiceLanguage) {
        guard supportsAppleSynthesis(for: language),
              let voice = AVSpeechSynthesisVoice(language: language.rawValue) else {
            if reportedMissingAppleVoiceLanguages.insert(language).inserted {
                onError?(.missingAppleVoice(language))
            }
            let completion = speakCompletion
            speakCompletion = nil
            isSpeaking = false
            completion?()
            return
        }
        try? preparePlayback()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.04
        utterance.pitchMultiplier = 1.0
        currentUtterance = utterance
        synthesizer.speak(utterance)
    }

    private func speakWithOpenAI(text: String, apiKey: String, settings: VoiceAppSettings) async throws {
        let id = playbackID
        let mp3Data = try await openAIAudio.synthesizeSpeech(
            text: text,
            apiKey: apiKey,
            settings: settings
        )
        try Task.checkCancellation()

        guard id == playbackID else { throw CancellationError() }
        try preparePlayback()
        let player = try AVAudioPlayer(data: mp3Data, fileTypeHint: AVFileType.mp3.rawValue)
        player.delegate = self
        player.volume = 1.0
        player.prepareToPlay()
        audioPlayer = player
        guard player.play() else {
            audioPlayer = nil
            stopInterruptionMonitor()
            throw OpenAIAudioError.invalidResponse("AVAudioPlayer failed to start gpt-audio-1.5 playback.")
        }
    }

    // Monitor only hands-free replies, and only with hardware voice processing.
    // Preserve the start of the interruption across the switch back to recognition.
    private func preparePlayback() throws {
        if allowInterruption, !isRecording {
            do {
                try audioSession.setCategory(.playAndRecord, mode: .voiceChat,
                                             options: [.defaultToSpeaker, .allowBluetoothHFP])
                try audioSession.setActive(true, options: [])
                isAudioSessionActive = true
                let input = audioEngine.inputNode
                try input.setVoiceProcessingEnabled(true)
                if input.isVoiceProcessingEnabled, let format = validInputFormat(for: input) {
                    let id = playbackID
                    let ready = ProcessInfo.processInfo.systemUptime + 0.25
                    input.removeTap(onBus: 0)
                    let tap = MicrophoneTap.interruption(ready: ready) { [weak self] copy, rms in
                        guard let self, self.monitoringPlayback, self.playbackID == id else { return }
                        self.observeInterruption(copy, rms: rms)
                    }
                    input.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap)
                    monitoringPlayback = true
                    try audioEngine.start()
                    return
                }
            } catch {
                // A route without echo cancellation still supports tap-to-interrupt.
                stopInterruptionMonitor()
            }
        }
        let input = audioEngine.inputNode
        if !audioEngine.isRunning, input.isVoiceProcessingEnabled {
            try? input.setVoiceProcessingEnabled(false)
        }
        try configureAudioSession(forPlayback: true)
    }

    private func observeInterruption(_ pcm: AVAudioPCMBuffer, rms: Float) {
        let duration = Double(pcm.frameLength) / pcm.format.sampleRate
        guard duration > 0 else { return }
        interruptionAudio.append(pcm)
        if Double(interruptionAudio.count) * duration > 0.5 { interruptionAudio.removeFirst() }
        loudSeconds = rms > 0.044 ? loudSeconds + duration : 0
        guard loudSeconds >= 0.12 else { return }
        let preRoll = interruptionAudio
        stopSpeaking()
        interruptionAudio = preRoll
        onBargeInDetected?()
        interruptionAudio.removeAll()
    }

    private func stopInterruptionMonitor() {
        guard monitoringPlayback else { return }
        monitoringPlayback = false
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        loudSeconds = 0
        interruptionAudio.removeAll()
    }

    private func finishPlayback() {
        let completion = speakCompletion
        stopSpeaking()
        completion?()
    }

    // MARK: - Audio DSP Helpers

    private func validInputFormat(for inputNode: AVAudioInputNode) -> AVAudioFormat? {
        let outputFormat = inputNode.outputFormat(forBus: 0)
        if outputFormat.sampleRate > 0 && outputFormat.channelCount > 0 {
            return outputFormat
        }
        let inputFormat = inputNode.inputFormat(forBus: 0)
        if inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 {
            return inputFormat
        }
        return nil
    }
}

extension SpeechEngine: AVSpeechSynthesizerDelegate {
    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.currentUtterance.map(ObjectIdentifier.init) == utteranceID else { return }
            self.finishPlayback()
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.currentUtterance.map(ObjectIdentifier.init) == utteranceID else { return }
            self.finishPlayback()
        }
    }
}

extension SpeechEngine: AVAudioPlayerDelegate {
    public nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor in
            guard self.audioPlayer.map(ObjectIdentifier.init) == playerID else { return }
            self.finishPlayback()
        }
    }

    public nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }
}
