import Foundation
import VelaCore
import WatchConnectivity
import WatchKit

enum WatchL10n {
    private static func localizedBundle(for language: VoiceLanguage) -> Bundle {
        let code = language == .estonian ? "et" : "en"
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let localized = Bundle(path: path) {
            return localized
        }
        return .main
    }

    static func string(_ key: String.LocalizationValue, language: VoiceLanguage) -> String {
        String(localized: key, bundle: localizedBundle(for: language), locale: Locale(identifier: language.rawValue))
    }
}

enum WatchAssistantState: Equatable {
    case idle
    case listening
    case sending
    case working(String)
    case speaking
    case error(String)

    var isBusy: Bool {
        switch self {
        case .sending, .working: return true
        default: return false
        }
    }
}

struct WatchChatTurn: Identifiable, Codable, Equatable {
    let id: String
    let isUser: Bool
    let text: String
    let timestamp: Date
}

@MainActor
final class WatchVoiceController: NSObject, ObservableObject, WCSessionDelegate {
    private static let threadIdKey = "vela.watch.threadId.v1"
    private static let messagesKey = "vela.watch.messages.v1"
    private static let languageKey = "vela.watch.language.v1"
    private static let pendingLanguageKey = "vela.watch.pendingLanguage.v1"

    @Published var state: WatchAssistantState = .idle
    @Published var language: VoiceLanguage = .englishUS {
        didSet { CoreL10n.preferredLanguage = language }
    }
    @Published var instanceName: String = "Vela"
    @Published var isPhoneReachable: Bool = false
    @Published private(set) var checkingConnection = false
    @Published var currentThreadId: String?
    @Published var messages: [WatchChatTurn] = []
    @Published var lastTranscript: String = ""
    @Published var lastReplyText: String = ""
    @Published var voiceNotice: String?

    let audioEngine = WatchAudioEngine()

    private let reassembler = WatchEnvelopeReassembler()
    private var serverID: UUID?
    private var startsNewThread = false
    private var captureID = UUID()
    private var requestTimeout: Task<Void, Never>?
    private var activeRequestId: String? {
        didSet {
            requestTimeout?.cancel()
            UserDefaults.standard.set(activeRequestId, forKey: "vela.watch.request")
            guard let id = activeRequestId else { return }
            requestTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(310)) } catch { return }
                guard let self, self.activeRequestId == id else { return }
                self.activeRequestId = nil
                self.state = .error(WatchL10n.string("The reply timed out. Check your iPhone.", language: self.language))
            }
        }
    }
    private var lastHandledReplyRequestId: String?
    private var lastRecordedTranscriptRequestId: String?
    private var audioByTurnId: [String: Data] = [:]
    private var hasAutoStartedOnce: Bool = false
    private var pendingLanguageCode: String?

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    override init() {
        super.init()
        loadPersistedThread()
        wireAudioCallbacks()
        if let session {
            session.delegate = self
            session.activate()
        }
    }

    func onAppear() {
        requestStateSync()
        if !hasAutoStartedOnce {
            hasAutoStartedOnce = true
            // Ask on the first tap. Subsequent sessions can still start hands-free.
            guard audioEngine.hasMicrophonePermission else { return }
            let initialCapture = captureID
            Task {
                // Let the first SwiftUI watch frame render before activating audio hardware
                try? await Task.sleep(for: .milliseconds(250))
                if self.state == .idle && initialCapture == self.captureID && self.activeRequestId == nil {
                    await startListening()
                }
            }
        }
    }

    func handleOrbTap() {
        guard !checkingConnection else { return }
        switch state {
        case .idle, .error:
            Task { await startListening() }

        case .listening:
            WKInterfaceDevice.current().play(.click)
            audioEngine.finishRecordingNow()
            if state == .listening {
                state = .idle
            }

        case .speaking:
            audioEngine.stopSpeaking()
            Task { await startListening() }

        case .sending, .working:
            WKInterfaceDevice.current().play(.click)
            activeRequestId = nil
            Task { await startListening() }
        }
    }

    func startListening() async {
        activeRequestId = nil
        captureID = UUID()
        let attempt = captureID
        audioEngine.stopSpeaking()
        guard let session else { return connectionFailed() }
        if session.activationState != .activated || !session.isReachable {
            // WatchConnectivity may still be activating on a cold launch.
            checkingConnection = true
            if session.activationState == .notActivated { session.activate() }
            try? await Task.sleep(for: .milliseconds(850))
            guard captureID == attempt else { return }
            checkingConnection = false
            guard !Task.isCancelled, session.activationState == .activated, session.isReachable else {
                return connectionFailed()
            }
        }
        isPhoneReachable = true
        let granted = await audioEngine.requestMicrophonePermission()
        guard attempt == captureID else { return }
        guard granted else {
            state = .error(WatchL10n.string("Allow microphone access in Settings to speak.", language: language))
            WKInterfaceDevice.current().play(.failure)
            return
        }
        guard session.activationState == .activated, session.isReachable else { return connectionFailed() }
        WKInterfaceDevice.current().play(.start)
        state = .listening
        audioEngine.startRecording()
    }

    private func connectionFailed() {
        isPhoneReachable = false
        state = .idle
        WKInterfaceDevice.current().play(.failure)
    }

    func replayTurn(_ turn: WatchChatTurn) {
        captureID = UUID()
        checkingConnection = false
        let audio = audioByTurnId[turn.id]
        state = .speaking
        audioEngine.playReply(mp3Data: audio, fallbackText: turn.text, language: language) { [weak self] in
            if self?.state == .speaking {
                self?.state = .idle
            }
        }
    }

    func toggleLanguage() {
        language = (language == .estonian) ? .englishUS : .estonian
        pendingLanguageCode = language.rawValue
        persistThreadState()
        WKInterfaceDevice.current().play(.click)
        flushPendingLanguage(transferIfUnreachable: true)
    }

    private func flushPendingLanguage(transferIfUnreachable: Bool) {
        guard let code = pendingLanguageCode else { return }
        let header = WatchEnvelopeHeader(kind: .setLanguage, languageCode: code)
        if let session, session.activationState == .activated {
            if session.isReachable, let data = try? WatchEnvelopeCodec.encode(WatchEnvelope(header: header)) {
                session.sendMessageData(data, replyHandler: { [weak self] _ in
                    Task { @MainActor [weak self] in
                        if self?.pendingLanguageCode == code {
                            self?.pendingLanguageCode = nil
                            self?.persistThreadState()
                        }
                    }
                }, errorHandler: { [weak self] _ in
                    if transferIfUnreachable {
                        self?.session?.transferUserInfo(["kind": WatchMessageKind.setLanguage.rawValue, "languageCode": code])
                    }
                })
                return
            }
            if transferIfUnreachable {
                session.transferUserInfo(["kind": WatchMessageKind.setLanguage.rawValue, "languageCode": code])
            }
        }
    }

    func startNewConversation() {
        resetConversation()
        startsNewThread = true
        persistThreadState()
        WKInterfaceDevice.current().play(.click)
        sendControlEnvelope(WatchEnvelope(header: WatchEnvelopeHeader(kind: .newThread)))
    }

    private func resetConversation() {
        captureID = UUID()
        checkingConnection = false
        audioEngine.cancelRecording()
        startsNewThread = false
        currentThreadId = nil
        messages.removeAll()
        audioByTurnId.removeAll()
        lastTranscript = ""
        lastReplyText = ""
        activeRequestId = nil
        audioEngine.stopSpeaking()
        state = .idle
        persistThreadState()
    }

    // MARK: - Private Relay Helpers

    private func wireAudioCallbacks() {
        audioEngine.onRecordingFinished = { [weak self] wavData in
            guard self?.state == .listening else { return }
            self?.sendRecordedAudio(wavData)
        }
        audioEngine.onError = { [weak self] error in
            guard let self else { return }
            let message: String
            switch error {
            case .audioUnavailable(let underlying):
                message = WatchL10n.string("Audio unavailable: \(underlying.localizedDescription)", language: self.language)
            case .noMicrophone:
                message = WatchL10n.string("No active microphone available.", language: self.language)
            case .formatConfigurationFailed:
                message = WatchL10n.string("Could not configure watch audio format.", language: self.language)
            case .micStartFailed(let underlying):
                message = WatchL10n.string("Mic start failed: \(underlying.localizedDescription)", language: self.language)
            }
            self.state = .error(message)
            WKInterfaceDevice.current().play(.failure)
        }
        audioEngine.onMissingSystemVoice = { [weak self] lang in
            self?.voiceNotice = WatchL10n.string(
                "No Apple voice for \(lang.displayName). Replies are shown as text.",
                language: lang
            )
        }
    }

    private func requestStateSync() {
        sendControlEnvelope(WatchEnvelope(header: WatchEnvelopeHeader(kind: .syncState)))
    }

    private func sendControlEnvelope(_ envelope: WatchEnvelope) {
        guard let session, session.activationState == .activated, session.isReachable,
              let data = try? WatchEnvelopeCodec.encode(envelope) else {
            return
        }
        session.sendMessageData(data, replyHandler: nil, errorHandler: nil)
    }

    private func sendRecordedAudio(_ wavData: Data) {
        guard let session, session.activationState == .activated, session.isReachable else {
            isPhoneReachable = false
            state = .error(WatchL10n.string("Message not sent. Bring your iPhone nearby and tap to try again.", language: language))
            WKInterfaceDevice.current().play(.failure)
            return
        }

        let reqId = UUID().uuidString
        activeRequestId = reqId
        state = .sending
        WKInterfaceDevice.current().play(.directionUp)

        let header = WatchEnvelopeHeader(
            kind: .voiceAudio,
            requestId: reqId,
            threadId: currentThreadId,
            serverID: serverID,
            startsNewThread: startsNewThread,
            languageCode: language.rawValue,
            audioFormat: "wav"
        )

        guard let frames = try? WatchEnvelopeCodec.encodeChunked(WatchEnvelope(header: header, audioData: wavData)),
              !frames.isEmpty else {
            activeRequestId = nil
            state = .error(WatchL10n.string("Failed to encode audio.", language: language))
            return
        }

        sendAudioFramesSequentially(frames, index: 0, requestId: reqId, via: session)
    }

    private func sendAudioFramesSequentially(_ frames: [Data], index: Int, requestId reqId: String, via session: WCSession) {
        guard index < frames.count else {
            if activeRequestId == reqId, state == .sending {
                state = .working(WatchL10n.string("Transcribing…", language: language))
            }
            return
        }

        session.sendMessageData(frames[index], replyHandler: { [weak self] _ in
            Task { @MainActor in
                guard let self, self.activeRequestId == reqId else { return }
                self.sendAudioFramesSequentially(frames, index: index + 1, requestId: reqId, via: session)
            }
        }, errorHandler: { [weak self] error in
            Task { @MainActor in
                guard let self, self.activeRequestId == reqId else { return }
                self.activeRequestId = nil
                self.state = .error(error.localizedDescription)
                WKInterfaceDevice.current().play(.failure)
            }
        })
    }

    private func handleIncomingEnvelope(_ envelope: WatchEnvelope) {
        let header = envelope.header
        // Every delivery path checks ownership before applying metadata or starting playback.
        if header.kind == .syncState {
            if let previous = serverID, previous != header.serverID { resetConversation() }
            serverID = header.serverID
        } else {
            guard header.belongsToRequest(activeRequestId, server: serverID) else { return }
            if let id = header.serverID { serverID = id }
        }
        if let code = header.languageCode, let lang = VoiceLanguage(rawValue: code) {
            if let pending = pendingLanguageCode {
                if pending == code {
                    pendingLanguageCode = nil
                    language = lang
                } else {
                    flushPendingLanguage(transferIfUnreachable: false)
                }
            } else {
                language = lang
            }
        }
        if let inst = header.instanceName, !inst.isEmpty {
            instanceName = inst
        }
        if header.kind != .syncState {
            if header.startsNewThread == true {
                startsNewThread = true
                currentThreadId = nil
                persistThreadState()
            } else if let tid = header.threadId, !tid.isEmpty {
                startsNewThread = false
                if currentThreadId != tid {
                    currentThreadId = tid
                    persistThreadState()
                }
            }
        }

        switch header.kind {
        case .syncState:
            persistThreadState()

        case .status:
            // Never clobber an active reply speaking session with a late status frame
            guard state != .speaking else { return }
            if let transcript = header.transcript, !transcript.isEmpty {
                lastTranscript = transcript
                recordUserTranscript(requestId: header.requestId, text: transcript)
            }
            let status = header.statusText ?? WatchL10n.string("Thinking…", language: language)
            state = .working(status)

        case .reply:
            let text = header.replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            presentAndSpeakReply(requestId: header.requestId, text: text, audioData: envelope.audioData)

        case .error:
            activeRequestId = nil
            state = .error(header.errorMessage ?? WatchL10n.string("Something went wrong.", language: language))
            WKInterfaceDevice.current().play(.failure)

        case .voiceAudio, .newThread, .setLanguage:
            break
        }
    }

    private func recordUserTranscript(requestId: String, text: String) {
        guard lastRecordedTranscriptRequestId != requestId else { return }
        lastRecordedTranscriptRequestId = requestId
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        messages.append(WatchChatTurn(id: "u_\(requestId)", isUser: true, text: trimmed, timestamp: Date()))
        trimAndPersistMessages()
    }

    private nonisolated static func parseApplicationContextHeader(_ ctx: [String: Any]) -> WatchEnvelopeHeader? {
        guard let raw = ctx["kind"] as? String, let kind = WatchMessageKind(rawValue: raw),
              let request = ctx["requestId"] as? String else { return nil }
        return WatchEnvelopeHeader(
            kind: kind,
            requestId: request,
            threadId: ctx["threadId"] as? String,
            serverID: (ctx["serverID"] as? String).flatMap(UUID.init(uuidString:)),
            startsNewThread: ctx["startsNewThread"] as? Bool,
            languageCode: ctx["languageCode"] as? String,
            replyText: ctx["replyText"] as? String,
            instanceName: ctx["instanceName"] as? String,
            errorMessage: ctx["errorMessage"] as? String
        )
    }

    private func applyApplicationContextHeader(_ header: WatchEnvelopeHeader?, speakIfNew: Bool, audio: Data? = nil) {
        guard let header else { return }
        if header.kind == .reply && !speakIfNew {
            guard header.belongsToRequest(activeRequestId, server: serverID), let rawReply = header.replyText else { return }
            let reply = RoutineTaskExtractor.displayText(from: rawReply).trimmingCharacters(in: .whitespacesAndNewlines)
            if let id = header.serverID { serverID = id }
            activeRequestId = nil
            lastHandledReplyRequestId = header.requestId
            if header.startsNewThread == true {
                currentThreadId = nil
                startsNewThread = true
            } else if let id = header.threadId {
                currentThreadId = id
                startsNewThread = false
            }
            guard !reply.isEmpty else {
                state = .idle
                return
            }
            lastReplyText = reply
            state = .idle
            messages.append(WatchChatTurn(id: "a_\(header.requestId)", isUser: false, text: reply, timestamp: Date()))
            trimAndPersistMessages()
            return
        }
        handleIncomingEnvelope(WatchEnvelope(header: header, audioData: audio))
    }

    private func presentAndSpeakReply(requestId: String, text: String, audioData: Data?) {
        guard lastHandledReplyRequestId != requestId else { return }
        lastHandledReplyRequestId = requestId
        activeRequestId = nil

        let trimmed = RoutineTaskExtractor.displayText(from: text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            state = .idle
            return
        }

        let turnId = "a_\(requestId)"
        lastReplyText = trimmed
        if let audioData {
            audioByTurnId[turnId] = audioData
        }
        messages.append(WatchChatTurn(id: turnId, isUser: false, text: trimmed, timestamp: Date()))
        trimAndPersistMessages()

        // Avoid firing WKInterfaceDevice.play(.success) right before AVAudioPlayer —
        // watchOS system chimes can duck or interrupt speaker playback mid-sentence!
        state = .speaking
        audioEngine.playReply(mp3Data: audioData, fallbackText: trimmed, language: language) { [weak self] in
            if self?.state == .speaking {
                self?.state = .idle
            }
        }
    }

    // MARK: - Persistence

    private func trimAndPersistMessages() {
        if messages.count > 20 {
            messages.removeFirst(messages.count - 20)
        }
        let retained = Set(messages.map(\.id))
        audioByTurnId = audioByTurnId.filter { retained.contains($0.key) }
        persistThreadState()
    }

    private func loadPersistedThread() {
        let defaults = UserDefaults.standard
        serverID = defaults.string(forKey: "vela.watch.server").flatMap(UUID.init(uuidString:))
        activeRequestId = defaults.string(forKey: "vela.watch.request")
        startsNewThread = defaults.bool(forKey: "vela.watch.new")
        currentThreadId = defaults.string(forKey: Self.threadIdKey)
        if let rawLang = defaults.string(forKey: Self.languageKey),
           let parsed = VoiceLanguage(rawValue: rawLang) {
            language = parsed
        }
        pendingLanguageCode = defaults.string(forKey: Self.pendingLanguageKey)
        if let data = defaults.data(forKey: Self.messagesKey),
           let decoded = try? JSONDecoder().decode([WatchChatTurn].self, from: data) {
            messages = decoded
            if let lastReply = decoded.last(where: { !$0.isUser }) {
                lastReplyText = lastReply.text
            }
            if let lastUser = decoded.last(where: { $0.isUser }) {
                lastTranscript = lastUser.text
            }
        }
    }

    private func persistThreadState() {
        let defaults = UserDefaults.standard
        defaults.set(serverID?.uuidString, forKey: "vela.watch.server")
        defaults.set(startsNewThread, forKey: "vela.watch.new")
        defaults.set(currentThreadId, forKey: Self.threadIdKey)
        defaults.set(language.rawValue, forKey: Self.languageKey)
        defaults.set(pendingLanguageCode, forKey: Self.pendingLanguageKey)
        if let data = try? JSONEncoder().encode(messages) {
            defaults.set(data, forKey: Self.messagesKey)
        }
    }

    // MARK: - WCSessionDelegate

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let reachable = session.isReachable
        let header = Self.parseApplicationContextHeader(session.receivedApplicationContext)
        Task { @MainActor in
            self.isPhoneReachable = reachable
            self.applyApplicationContextHeader(header, speakIfNew: false)
            self.flushPendingLanguage(transferIfUnreachable: false)
            self.requestStateSync()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isPhoneReachable = reachable
            if reachable {
                self.flushPendingLanguage(transferIfUnreachable: false)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        do {
            guard let envelope = try reassembler.ingest(messageData) else { return }
            Task { @MainActor in
                self.handleIncomingEnvelope(envelope)
            }
        } catch {
            let ns = error as NSError
            Log.watch.error("Watch failed to decode messageData bytes=\(messageData.count, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        replyHandler(Data())
        do {
            guard let envelope = try reassembler.ingest(messageData) else { return }
            Task { @MainActor in
                self.handleIncomingEnvelope(envelope)
            }
        } catch {
            let ns = error as NSError
            Log.watch.error("Watch failed to decode messageData with replyHandler bytes=\(messageData.count, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let header = Self.parseApplicationContextHeader(applicationContext)
        Task { @MainActor in
            self.applyApplicationContextHeader(header, speakIfNew: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let audioData: Data?
        do {
            audioData = try Data(contentsOf: file.fileURL)
        } catch {
            let ns = error as NSError
            Log.watch.error("Watch failed to read transferred audio file domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            audioData = nil
        }
        let header = Self.parseApplicationContextHeader(file.metadata ?? [:])
        Task { @MainActor in
            self.applyApplicationContextHeader(header, speakIfNew: true, audio: audioData)
        }
    }
}
