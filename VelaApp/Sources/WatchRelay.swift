import Foundation
import Observation
import UIKit
import VelaCore

/// Manages Apple Watch WatchConnectivity relay, Watch background execution task,
/// pending Watch thread requests, and audio/text reply synthesis.
@MainActor
@Observable
public final class WatchRelay {
    struct PendingWatchRequest {
        let requestId: String
        let threadId: String
        let serverId: UUID
        let title: String
        let instanceName: String
        let language: VoiceLanguage
        let deadline: Date
    }

    @ObservationIgnored public let watchBridge = WatchBridgeManager()
    @ObservationIgnored private let connection: ConnectionStore
    @ObservationIgnored private let chat: ChatStore
    @ObservationIgnored private let voice: VoiceCoordinator

    @ObservationIgnored private var watchThreadRequests: [String: PendingWatchRequest] = [:]
    @ObservationIgnored private var watchProcessing: Task<Void, Never>?
    @ObservationIgnored private var watchBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var watchArmedNewThreadServerId: UUID?
    @ObservationIgnored private var hasActivatedWatchSession = false

    @ObservationIgnored var onEnsureWatcherRunning: (() -> Void)?
    @ObservationIgnored var onRefreshWorkspace: ((Bool) async -> Void)?
    @ObservationIgnored var onPostBackgroundHandoffNotification: ((UUID, String, String, String) -> Void)?
    @ObservationIgnored var watchAppleSpeechTranscriber: ((Data, VoiceLanguage) async throws -> String)?
    @ObservationIgnored var envelopeSender: ((WatchEnvelope, Bool) -> Void)?

    init(connection: ConnectionStore, chat: ChatStore, voice: VoiceCoordinator) {
        self.connection = connection
        self.chat = chat
        self.voice = voice
    }

    var hasActiveRequests: Bool { !watchThreadRequests.isEmpty }
    var isActivated: Bool { watchBridge.onActivated != nil }
    var isWatchReachable: Bool { watchBridge.isWatchReachable }

    func hasRequest(for watchedId: String) -> Bool {
        watchThreadRequests[watchedId] != nil
    }

    func consumeRequest(for watchedId: String) -> PendingWatchRequest? {
        watchThreadRequests.removeValue(forKey: watchedId)
    }

    func wireWatchCallbacks(activateSession: Bool = true) {
        watchBridge.onActivated = { [weak self] in self?.syncWatchState() }
        watchBridge.onEnvelopeReceived = { [weak self] envelope in
            self?.handleWatchEnvelope(envelope)
        }
        if activateSession && !hasActivatedWatchSession {
            hasActivatedWatchSession = true
            watchBridge.activate()
        }
        syncWatchState()
    }

    private func deliverWatchEnvelope(_ envelope: WatchEnvelope, forceApplicationContext: Bool = false) {
        if let envelopeSender {
            envelopeSender(envelope, forceApplicationContext)
            return
        }
        if forceApplicationContext {
            watchBridge.sendEnvelopeViaApplicationContext(envelope)
        } else {
            watchBridge.sendEnvelope(envelope)
        }
    }

    func syncWatchState() {
        watchBridge.syncState(
            language: connection.settings.language,
            instanceName: connection.activeInstance?.name,
            serverID: connection.activeInstanceId
        )
    }

    func expireTimedOutRequests() {
        for (id, request) in watchThreadRequests where request.deadline < Date() {
            watchThreadRequests[id] = nil
            sendWatchError(
                requestId: request.requestId,
                message: L10n.string("The reply timed out. Check the conversation on iPhone.", language: request.language)
            )
        }
        if watchThreadRequests.isEmpty && watchProcessing == nil { endWatchBackgroundTask() }
    }

    func resetForActivation() {
        for request in watchThreadRequests.values {
            sendWatchError(
                requestId: request.requestId,
                message: L10n.string("Server changed. Check the original conversation on iPhone.", language: request.language)
            )
        }
        watchThreadRequests.removeAll()
        watchArmedNewThreadServerId = nil
        endWatchBackgroundTask()
        syncWatchState()
    }

    func resetAll() {
        watchProcessing?.cancel()
        watchProcessing = nil
        watchThreadRequests.removeAll()
        watchArmedNewThreadServerId = nil
        endWatchBackgroundTask()
    }

    // MARK: - Background Task

    private func beginWatchBackgroundTask() {
        endWatchBackgroundTask()
        watchBackgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "VelaWatchRelay") { [weak self] in
            Task { @MainActor in
                self?.handleBackgroundTaskExpiration()
            }
        }
    }

    func handleBackgroundTaskExpiration() {
        let pending = watchThreadRequests
        watchThreadRequests.removeAll()
        watchProcessing?.cancel()
        watchProcessing = nil
        Log.watch.info("Watch background task expired; handing off count=\(pending.count, privacy: .public)")
        for request in pending.values {
            let handoff = L10n.string(
                "Still working. Open Vela on iPhone to see the reply.",
                language: request.language
            )
            let header = WatchEnvelopeHeader(
                kind: .reply,
                requestId: request.requestId,
                threadId: request.threadId,
                serverID: request.serverId,
                languageCode: request.language.rawValue,
                replyText: handoff,
                instanceName: request.instanceName
            )
            deliverWatchEnvelope(WatchEnvelope(header: header), forceApplicationContext: true)
            onPostBackgroundHandoffNotification?(
                request.serverId,
                request.threadId,
                request.title,
                handoff
            )
        }
        endWatchBackgroundTask()
    }

    private func endWatchBackgroundTask() {
        if watchBackgroundTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(watchBackgroundTaskId)
            watchBackgroundTaskId = .invalid
        }
    }

    // MARK: - Envelope Handling

    private func handleWatchEnvelope(_ envelope: WatchEnvelope) {
        let header = envelope.header
        switch header.kind {
        case .syncState:
            syncWatchState()

        case .newThread:
            watchProcessing?.cancel()
            watchProcessing = nil
            watchThreadRequests.removeAll()
            endWatchBackgroundTask()
            syncWatchState()

        case .setLanguage:
            if let code = header.languageCode, let lang = VoiceLanguage(rawValue: code) {
                var updated = connection.settings
                updated.language = lang
                connection.saveSettings(updated)
            }

        case .voiceAudio:
            watchProcessing?.cancel()
            watchProcessing = Task {
                await processWatchVoiceRequest(envelope)
                if !Task.isCancelled {
                    watchProcessing = nil
                    if watchThreadRequests.isEmpty { endWatchBackgroundTask() }
                }
            }

        case .status, .reply, .error:
            break
        }
    }

    func processWatchVoiceRequest(_ envelope: WatchEnvelope) async {
        let requestLang = envelope.header.languageCode.flatMap(VoiceLanguage.init(rawValue:)) ?? connection.settings.language
        guard let instance = connection.activeInstance, connection.isActiveInstanceConnected,
              envelope.header.serverID == nil || envelope.header.serverID == instance.id else {
            sendWatchError(
                requestId: envelope.header.requestId,
                message: L10n.string("Check the selected server on iPhone.", language: requestLang)
            )
            syncWatchState()
            return
        }
        beginWatchBackgroundTask()
        onEnsureWatcherRunning?()

        let header = envelope.header
        let requestId = header.requestId
        let effectiveLang = header.languageCode.flatMap(VoiceLanguage.init(rawValue:)) ?? connection.settings.language
        var effectiveSettings = connection.settings
        effectiveSettings.language = effectiveLang

        guard let wavData = envelope.audioData, !wavData.isEmpty else {
            sendWatchError(requestId: requestId, message: L10n.string("No audio received.", language: effectiveLang))
            endWatchBackgroundTask()
            return
        }
        let key = connection.openAIAPIKey
        let useOpenAI = effectiveSettings.sttEngine == .openAI && !key.isEmpty
        let transcript: String
        do {
            watchBridge.sendEnvelope(
                WatchEnvelope(
                    header: WatchEnvelopeHeader(
                        kind: .status,
                        requestId: requestId,
                        languageCode: effectiveLang.rawValue,
                        statusText: L10n.string("Transcribing…", language: effectiveLang)
                    )
                )
            )
            if useOpenAI {
                transcript = try await OpenAIAudioClient().transcribe(
                    wavData: wavData,
                    apiKey: key,
                    settings: effectiveSettings,
                    promptHints: voice.buildTranscriptionPromptHints()
                )
            } else if !voice.speechEngine.supportsAppleRecognition(for: effectiveLang) {
                throw AppleSpeechTranscriptionError.recognizerUnavailable(language: effectiveLang)
            } else if let customTranscriber = watchAppleSpeechTranscriber {
                transcript = try await customTranscriber(wavData, effectiveLang)
            } else {
                transcript = try await voice.speechEngine.transcribeWAV(wavData, language: effectiveLang)
            }
        } catch {
            guard !Task.isCancelled else { return }
            sendWatchError(requestId: requestId, message: error.localizedDescription)
            endWatchBackgroundTask()
            return
        }

        guard !Task.isCancelled, instance == connection.activeInstance else { return }
        guard !transcript.isEmpty else {
            sendWatchError(requestId: requestId, message: L10n.string("Didn't catch that.", language: effectiveLang))
            endWatchBackgroundTask()
            return
        }

        watchBridge.sendEnvelope(
            WatchEnvelope(
                header: WatchEnvelopeHeader(
                    kind: .status,
                    requestId: requestId,
                    languageCode: effectiveLang.rawValue,
                    transcript: transcript,
                    statusText: L10n.string("Thinking…", language: effectiveLang)
                )
            )
        )

        do {
            let armedNew = watchArmedNewThreadServerId == instance.id
            watchArmedNewThreadServerId = nil
            var destination: ConversationDestination = (header.startsNewThread == true || armedNew) ? .new : .today
            var focus: WatchedThread?
            if destination != .new, let id = header.threadId, !id.isEmpty {
                let summary = chat.assistantThreads.first { $0.id == id }
                let client = connection.mcpClient(for: instance)
                let project = try await connection.resolveAssistantProjectId(for: instance, client: client)
                let detail = try await client.readThread(threadId: id, limit: 8)
                guard !Task.isCancelled, connection.activeInstance == instance else { return }
                let title = detail.title ?? summary?.title ?? ""
                let stale = DailyStreamNaming.isDailyStreamTitle(title)
                    && title != DailyStreamNaming.todayTitle(for: chat.dailyNow())
                let inScope = project.map { detail.projectId == $0 || summary?.projectId == $0 }
                    ?? connection.scratchIDs(for: instance).contains(id)
                if !stale, summary?.settled != true, inScope {
                    destination = .thread(id)
                    focus = WatchedThread(
                        instanceId: instance.id, instanceName: instance.name, threadId: id,
                        title: title, baselineRunId: detail.latestRunId
                    )
                }
            }
            if destination == .today, let daily = chat.todayDailyStreamThread {
                focus = WatchedThread(
                    instanceId: instance.id, instanceName: instance.name,
                    threadId: daily.id, title: daily.title
                )
            }
            voice.appendTurn(VoiceTurnRecord(role: .user, text: transcript, instanceName: instance.name, threadTitle: focus?.title))
            let output = try await voice.routeVoice(
                transcript,
                destination: destination,
                instance: instance,
                settings: effectiveSettings,
                focus: focus
            )
            guard !Task.isCancelled else { return }
            if output.startsNewConversation {
                watchArmedNewThreadServerId = instance.id
                await sendWatchFinalReply(
                    requestId: requestId,
                    threadId: nil,
                    startsNewThread: true,
                    language: effectiveLang,
                    text: output.spokenReply
                )
            } else if let watched = output.threadToWatch {
                watchThreadRequests[watched.id] = PendingWatchRequest(
                    requestId: requestId,
                    threadId: watched.threadId,
                    serverId: watched.instanceId,
                    title: watched.title,
                    instanceName: watched.instanceName,
                    language: effectiveLang,
                    deadline: Date().addingTimeInterval(300)
                )
                let status = WatchEnvelopeHeader(
                    kind: .status, requestId: requestId, threadId: watched.threadId,
                    serverID: watched.instanceId, languageCode: effectiveLang.rawValue, transcript: transcript,
                    statusText: L10n.string("Working on it…", language: effectiveLang), instanceName: watched.instanceName
                )
                deliverWatchEnvelope(WatchEnvelope(header: status))
                Task { await onRefreshWorkspace?(true) }
            } else {
                await sendWatchFinalReply(
                    requestId: requestId,
                    threadId: output.focusedThread?.threadId,
                    language: effectiveLang,
                    text: output.spokenReply
                )
            }
        } catch {
            if !Task.isCancelled {
                sendWatchError(requestId: requestId, message: error.localizedDescription)
                endWatchBackgroundTask()
            }
        }
    }

    func sendWatchFinalReply(
        requestId: String,
        threadId: String?,
        startsNewThread: Bool? = nil,
        language: VoiceLanguage,
        text: String
    ) async {
        let epoch = connection.workspaceEpoch
        let spoken = SpeechTextCleaner.cleanForSpeech(text, language: language)
        let cleaned = spoken.isEmpty ? L10n.string("No reply available.", language: language) : spoken
        var ttsSettings = connection.settings
        ttsSettings.language = language

        var mp3Data: Data?
        let key = connection.openAIAPIKey
        if !key.isEmpty && connection.settings.ttsEngine == .openAI {
            do {
                mp3Data = try await OpenAIAudioClient().synthesizeSpeech(
                    text: cleaned,
                    apiKey: key,
                    settings: ttsSettings
                )
            } catch is CancellationError {
                return
            } catch {
                let ns = error as NSError
                Log.watch.warning("Watch OpenAI TTS failed, falling back to text domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
        }

        guard !Task.isCancelled, epoch == connection.workspaceEpoch else { return }
        let header = WatchEnvelopeHeader(
            kind: .reply,
            requestId: requestId,
            threadId: threadId,
            serverID: connection.activeInstanceId,
            startsNewThread: startsNewThread,
            languageCode: language.rawValue,
            replyText: cleaned,
            instanceName: connection.activeInstance?.name,
            audioFormat: mp3Data != nil ? "mp3" : nil
        )
        deliverWatchEnvelope(WatchEnvelope(header: header, audioData: mp3Data))

        if watchThreadRequests.isEmpty && watchProcessing == nil {
            endWatchBackgroundTask()
        }
    }

    func sendWatchError(requestId: String, message: String) {
        let header = WatchEnvelopeHeader(
            kind: .error,
            requestId: requestId,
            languageCode: connection.settings.language.rawValue,
            instanceName: connection.activeInstance?.name,
            errorMessage: message
        )
        deliverWatchEnvelope(WatchEnvelope(header: header))
    }
}
