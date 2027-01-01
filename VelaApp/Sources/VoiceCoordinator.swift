import Foundation
import Observation
import VelaCore

enum VoiceRecovery: Equatable {
    case speechSettings, systemSettings, retry
}

/// Coordinates modal hands-free Voice Mode, inline TTS and briefing playback,
/// voice command routing, and voice turn history.
@MainActor
@Observable
public final class VoiceCoordinator {
    public var isVoiceOverlayPresented: Bool = false
    public var state: VoiceEngineState = .idle
    public var isSessionActive: Bool = false
    public var focusedThread: WatchedThread?
    public var turns: [VoiceTurnRecord] = []
    public var statusBanner: String?
    private(set) var recovery: VoiceRecovery = .retry
    public var playingMessageId: String?

    @ObservationIgnored public let speechEngine: SpeechEngine
    @ObservationIgnored private let connection: ConnectionStore
    @ObservationIgnored private let chat: ChatStore
    @ObservationIgnored private let routinesStore: RoutinesStore
    @ObservationIgnored private var router: VoiceCommandRouter
    @ObservationIgnored private var voiceDestination: ConversationDestination = .today
    @ObservationIgnored private var voiceGeneration = UUID()
    @ObservationIgnored private var pausedByInterruption = false
    @ObservationIgnored private(set) var voiceRequestToWatch: WatchedThread.ID?
    @ObservationIgnored private(set) var announcementQueue: [ThreadUpdateAnnouncement] = []
    @ObservationIgnored private var briefingQueue: [String] = []

    @ObservationIgnored var onDeliverQueuedAnnouncement: ((ThreadUpdateAnnouncement) -> Void)?
    @ObservationIgnored var onRequestCompletionAlerts: (() -> Void)?
    @ObservationIgnored var onRefreshWorkspace: ((Bool) async -> Void)?

    init(
        connection: ConnectionStore,
        chat: ChatStore,
        routinesStore: RoutinesStore,
        speechEngine: SpeechEngine? = nil
    ) {
        self.speechEngine = speechEngine ?? SpeechEngine()
        self.connection = connection
        self.chat = chat
        self.routinesStore = routinesStore
        let registry = connection.clientRegistry
        self.router = VoiceCommandRouter(clientProvider: { registry.client(for: $0) })
        wireSpeechCallbacks()
    }

    // MARK: - Lifecycle & Reset

    func handleSettingsChanged(languageOrEngineChanged: Bool) {
        if languageOrEngineChanged && isSessionActive && state == .listening && !speechEngine.isCapturingSpeech {
            beginListeningTurn()
        }
    }

    func resetForActivation(continuingVoice: Bool) {
        if isVoiceOverlayPresented, !continuingVoice {
            pauseHandsFreeSession()
            isVoiceOverlayPresented = false
        }
        focusedThread = nil
        voiceDestination = .today
        voiceRequestToWatch = nil
        announcementQueue.removeAll()
        briefingQueue.removeAll()
        turns.removeAll()
        if !isSessionActive {
            speechEngine.stopSpeaking()
            playingMessageId = nil
        }
    }

    func resetAll() {
        announcementQueue.removeAll()
        pauseHandsFreeSession()
        statusBanner = nil
        resetForActivation(continuingVoice: false)
    }

    // MARK: - Inline Audio Playback & Briefings

    public func toggleSpeakMessage(id: String, text: String) {
        if playingMessageId == id && speechEngine.isSpeaking {
            speechEngine.stopSpeaking()
            playingMessageId = nil
            briefingQueue.removeAll()
            if !isSessionActive {
                speechEngine.deactivateAudioSession()
            }
            return
        }
        briefingQueue.removeAll()
        playingMessageId = id
        let displayText = RoutineTaskExtractor.displayText(from: text)
        let apiKey = connection.openAIAPIKey
        speechEngine.speak(
            text: displayText,
            settings: connection.settings,
            openAIAPIKey: apiKey.isEmpty ? nil : apiKey
        ) { [weak self] in
            self?.playingMessageId = nil
            if self?.isSessionActive != true {
                self?.speechEngine.deactivateAudioSession()
            }
        }
    }

    func briefingText(for thread: T3ThreadSummary, preview: String?) -> String {
        let language = connection.settings.language
        if let request = chat.daybookRequest(for: thread),
           let question = chat.runStates[request.key]?.question, question.requestId == request.requestID,
           let prompt = question.daybookPrompt {
            let choices = zip(prompt.options, prompt.optionDescriptions).map { label, detail in
                detail.isEmpty ? label : "\(label). \(detail)"
            }
            return ([prompt.text] + choices).joined(separator: " ")
        }
        let text = preview
            .map(RoutineTaskExtractor.displayText(from:))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch thread.status?.lowercased() {
        case "failed":
            // The cached answer may belong to a previous successful run.
            return L10n.string("Task failed.", language: language)
        case "waiting":
            return [L10n.string("Needs input.", language: language), text].filter { !$0.isEmpty }.joined(separator: " ")
        default:
            return text.isEmpty ? L10n.string("No reply available.", language: language) : text
        }
    }

    public func playAttentionBriefings(_ group: [T3ThreadSummary]? = nil) async {
        let threads = group ?? chat.attentionThreads
        var segments: [String] = []
        let epoch = connection.workspaceEpoch
        for thread in threads {
            guard epoch == connection.workspaceEpoch else { return }
            var preview = chat.threadReplyPreviews[thread.id]
            if preview?.isEmpty != false, thread.status?.lowercased() != "failed",
               let instance = connection.activeInstance,
               let detail = try? await connection.mcpClient(for: instance).readThread(threadId: thread.id, limit: 4) {
                guard epoch == connection.workspaceEpoch else { return }
                preview = detail.messages.last(where: \.isAssistant)?.text
                chat.threadReplyPreviews[thread.id] = preview
            }
            segments.append("\(thread.title). \(briefingText(for: thread, preview: preview))")
        }
        guard epoch == connection.workspaceEpoch, !isVoiceOverlayPresented, !segments.isEmpty else { return }
        briefingQueue = segments
        playNextBriefingSegment()
    }

    private func playNextBriefingSegment() {
        guard !briefingQueue.isEmpty else {
            playingMessageId = nil
            if !isSessionActive {
                speechEngine.deactivateAudioSession()
            }
            return
        }
        let next = briefingQueue.removeFirst()
        playingMessageId = "briefing"
        let apiKey = connection.openAIAPIKey
        speechEngine.speak(
            text: next,
            settings: connection.settings,
            openAIAPIKey: apiKey.isEmpty ? nil : apiKey
        ) { [weak self] in
            self?.playNextBriefingSegment()
        }
    }

    public func testOpenAIVoice(settings draft: VoiceAppSettings, apiKey: String) async throws {
        try await speechEngine.testOpenAITTS(settings: draft, apiKey: apiKey)
    }

    // MARK: - Modal Voice Mode Lifecycle

    func openVoiceMode(destination: ConversationDestination) {
        guard connection.isActiveInstanceConnected else { return }
        voiceRequestToWatch = nil
        // Clearing text or starting voice mode must never launch a task thread.
        let safeDestination: ConversationDestination = destination.routineTaskId != nil ? .today : destination
        voiceDestination = safeDestination
        let resolvedTid = safeDestination == .today ? chat.todayDailyStreamThread?.id : safeDestination.threadId
        if let tid = resolvedTid, let instance = connection.activeInstance {
            let existing = chat.assistantThreads.first(where: { $0.id == tid })
            let matching = chat.activeChatDetail?.threadId == tid ? chat.activeChatDetail : nil
            let lastAssistant = chat.activeChatDetail?.threadId == tid
                ? chat.activeChatDetail?.messages.last(where: { $0.role.lowercased().contains("assistant") })
                : nil
            focusedThread = WatchedThread(
                instanceId: instance.id,
                instanceName: instance.name,
                threadId: tid,
                title: existing?.title ?? matching?.title ?? DailyStreamNaming.todayTitle(for: chat.dailyNow()),
                lastKnownStatus: existing?.status ?? matching?.status,
                lastAnnouncedMessageCount: matching?.messages.count ?? 0,
                lastAnnouncedItemId: lastAssistant?.itemId,
                lastAnnouncedAssistantText: lastAssistant?.text,
                baselineRunId: matching?.latestRunId,
                awaitingNewReply: false
            )
        } else {
            focusedThread = nil
        }
        speechEngine.stopSpeaking()
        playingMessageId = nil
        briefingQueue.removeAll()
        isVoiceOverlayPresented = true
        Task {
            await startHandsFreeSession()
        }
    }

    func openVoiceConversation() {
        let target = focusedThread.map { ConversationDestination.thread($0.threadId) } ?? voiceDestination
        closeVoiceMode()
        chat.openChat(target)
    }

    public func closeVoiceMode() {
        pauseHandsFreeSession()
        isVoiceOverlayPresented = false
        if let voiceRequestToWatch, chat.watchedThreads.contains(where: { $0.id == voiceRequestToWatch }) {
            onRequestCompletionAlerts?()
        }
        Task {
            await onRefreshWorkspace?(false)
        }
    }

    public func toggleHandsFreeSession() {
        if isSessionActive {
            pauseHandsFreeSession()
        } else {
            Task {
                await startHandsFreeSession()
            }
        }
    }

    public func startHandsFreeSession() async {
        guard isVoiceOverlayPresented else { return }
        voiceRequestToWatch = nil
        voiceGeneration = UUID()
        let generation = voiceGeneration
        let needsAppleSpeech = (connection.settings.sttEngine == .appleSystem) || connection.openAIAPIKey.isEmpty
        if needsAppleSpeech && !speechEngine.supportsAppleRecognition(for: connection.settings.language) {
            let message = SpeechEngineError.recognizerUnavailable(connection.settings.language)
                .localizedMessage(language: connection.settings.language)
            recovery = .speechSettings
            statusBanner = message
            state = .error(message)
            isSessionActive = false
            return
        }
        let granted = await speechEngine.requestPermissions(needsAppleSpeech: needsAppleSpeech)
        guard generation == voiceGeneration, isVoiceOverlayPresented else { return }
        statusBanner = nil
        guard granted else {
            recovery = speechEngine.speechRestricted ? .speechSettings : .systemSettings
            state = .error(speechEngine.permissionDeniedMessage(language: connection.settings.language))
            isSessionActive = false
            return
        }
        recovery = .retry
        isSessionActive = true
        beginListeningTurn()
    }

    public func pauseHandsFreeSession() {
        voiceGeneration = UUID()
        isSessionActive = false
        pausedByInterruption = false
        let queued = announcementQueue
        announcementQueue.removeAll()
        for item in queued { onDeliverQueuedAnnouncement?(item) }
        speechEngine.stopListening()
        speechEngine.stopSpeaking()
        speechEngine.deactivateAudioSession()
        playingMessageId = nil
        state = .idle
    }

    public func handleOrbTap() {
        switch state {
        case .speaking:
            speechEngine.stopSpeaking()
            if isSessionActive {
                beginListeningTurn(interrupted: true)
            } else {
                state = .idle
            }
        case .listening:
            if speechEngine.isCapturingSpeech {
                speechEngine.finishCurrentUtteranceNow()
            } else {
                pauseHandsFreeSession()
            }
        case .idle, .error:
            Task {
                await startHandsFreeSession()
            }
        case .transcribing, .processing:
            break
        }
    }

    // MARK: - Voice Loop Internals

    private func wireSpeechCallbacks() {
        speechEngine.onTranscriptionStarted = { [weak self] in
            self?.state = .transcribing
        }
        speechEngine.onUtteranceFinished = { [weak self] transcript in
            guard let self else { return }
            let generation = self.voiceGeneration
            Task { @MainActor in
                guard generation == self.voiceGeneration else { return }
                if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if self.isSessionActive {
                        self.beginListeningTurn()
                    }
                    return
                }
                await self.handleUserTranscript(transcript)
            }
        }
        speechEngine.onBargeInDetected = { [weak self] in
            guard let self else { return }
            if self.isSessionActive {
                self.beginListeningTurn(interrupted: true)
            }
        }
        speechEngine.onError = { [weak self] error in
            self?.handleSpeechEngineError(error)
        }
        speechEngine.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            if self.playingMessageId != nil {
                self.playingMessageId = nil
                self.briefingQueue.removeAll()
            }
            if self.isSessionActive {
                self.pausedByInterruption = true
                self.state = .idle
            }
        }
        speechEngine.onInterruptionEnded = { [weak self] shouldResume in
            guard let self, self.pausedByInterruption else { return }
            self.pausedByInterruption = false
            if shouldResume && self.isSessionActive && self.isVoiceOverlayPresented {
                self.beginListeningTurn()
            } else {
                self.isSessionActive = false
                self.state = .idle
                self.speechEngine.deactivateAudioSession()
            }
        }
        speechEngine.onRouteOrConfigurationChanged = { [weak self] in
            guard let self, self.isSessionActive, self.isVoiceOverlayPresented,
                  self.state == .listening else { return }
            self.beginListeningTurn()
        }
    }

    func handleSpeechEngineError(_ error: SpeechEngineError) {
        let message = error.localizedMessage(language: connection.settings.language)
        statusBanner = message
        switch error {
        case .recognizerUnavailable, .missingAPIKeyForVoice, .missingAppleVoice: recovery = .speechSettings
        default: recovery = .retry
        }
        guard !speechEngine.isSpeaking else { return }
        if !error.isRecoverable {
            isSessionActive = false
            state = .error(message)
            speechEngine.deactivateAudioSession()
            return
        }
        if isSessionActive {
            let generation = voiceGeneration
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                if generation == self.voiceGeneration, self.isSessionActive,
                   !self.speechEngine.isSpeaking, !self.speechEngine.isRecording {
                    self.beginListeningTurn()
                }
            }
        }
    }

    private func beginListeningTurn(interrupted: Bool = false) {
        guard isSessionActive else {
            state = .idle
            return
        }
        if !interrupted && !announcementQueue.isEmpty {
            deliverAnnouncement(announcementQueue.removeFirst())
            return
        }
        state = .listening
        let hints = buildTranscriptionPromptHints()
        let apiKey = connection.openAIAPIKey
        speechEngine.startListening(
            settings: connection.settings,
            openAIAPIKey: apiKey.isEmpty ? nil : apiKey,
            promptHints: hints
        )
    }

    func buildTranscriptionPromptHints() -> [String] {
        var hints = ["T3 Code", "routine"]
        hints.append(contentsOf: connection.instances.map(\.name))
        hints.append(contentsOf: routinesStore.routines.prefix(8).map(\.title))
        if let focusedTitle = focusedThread?.title, !focusedTitle.isEmpty {
            hints.append(focusedTitle)
        }
        return hints
    }

    func routeVoice(
        _ text: String,
        destination: ConversationDestination,
        instance: T3InstanceConfig,
        settings config: VoiceAppSettings,
        focus: WatchedThread?,
        generation: UUID? = nil
    ) async throws -> VoiceRouterOutput {
        let intent = VoiceIntent(text, serverNames: connection.instances.map(\.name))
        switch intent {
        case .control(let control):
            let project: String?
            switch control {
            case .listInstances, .switchInstance:
                project = connection.assistantProjectId
            case .listThreads, .listRoutines:
                let resolved = try await connection.resolveAssistantProjectId(for: instance, client: connection.mcpClient(for: instance))
                try Task.checkCancellation()
                guard instance == connection.activeInstance, generation == nil || generation == voiceGeneration else {
                    throw CancellationError()
                }
                connection.assistantProjectId = resolved
                project = resolved
            }
            let context = VoiceRouterContext(
                instances: connection.instances,
                activeInstanceId: instance.id,
                assistantProjectId: project,
                focusedThread: focus,
                settings: config
            )
            let output = await router.handleLocalControl(control, context: context)
            try Task.checkCancellation()
            guard instance == connection.activeInstance, generation == nil || generation == voiceGeneration else {
                throw CancellationError()
            }
            if let id = output.switchedInstanceId, let selected = connection.instances.first(where: { $0.id == id }) {
                connection.activate(selected, continuingVoice: generation != nil)
            }
            return output

        case .stop:
            let project = try await connection.resolveAssistantProjectId(for: instance, client: connection.mcpClient(for: instance))
            try Task.checkCancellation()
            guard instance == connection.activeInstance, generation == nil || generation == voiceGeneration else {
                throw CancellationError()
            }
            connection.assistantProjectId = project
            guard let focus, focus.instanceId == instance.id,
                  let run = focus.expectedRunId ?? focus.baselineRunId, let project else {
                return VoiceRouterOutput(spokenReply: L10n.string("Open Activity to stop a verified run.", language: config.language))
            }
            let key = T3RunKey(serverID: instance.id, projectId: project, threadId: focus.threadId, runId: run)
            if chat.runStates[key] == nil { chat.runStates[key] = RunState(key: key) }
            await chat.control(key, action: .interrupt)
            return VoiceRouterOutput(spokenReply: chat.runStates[key]?.notice ??
                L10n.string("Stop could not be confirmed.", language: config.language))

        case .newConversation(nil):
            return VoiceRouterOutput(
                spokenReply: L10n.string("Starting a new conversation.", language: config.language),
                startsNewConversation: true
            )

        case .message, .newConversation:
            let project = try await connection.resolveAssistantProjectId(for: instance, client: connection.mcpClient(for: instance))
            try Task.checkCancellation()
            guard instance == connection.activeInstance, generation == nil || generation == voiceGeneration else {
                throw CancellationError()
            }
            connection.assistantProjectId = project
            guard project != nil else {
                return VoiceRouterOutput(spokenReply: L10n.string("Select a T3 workspace first.", language: config.language))
            }
            let outgoingText: String
            var target: ConversationDestination
            if case .newConversation(let prompt) = intent {
                outgoingText = prompt ?? text
                target = .new
            } else {
                outgoingText = text
                // Never turn a voice turn into an implicit task thread launch.
                target = destination.routineTaskId != nil ? .today : destination
            }
            if let focus, focus.threadId == target.threadId, DailyStreamNaming.isDailyStreamTitle(focus.title),
               focus.title != DailyStreamNaming.todayTitle(for: chat.dailyNow()) {
                target = .today
            }
            let watched = try await chat.dispatch(
                VoiceCommandRouter.decoratePromptForVoice(outgoingText, language: config.language),
                destination: target,
                instance: instance,
                model: nil,
                enforceWorkspaceMatch: generation != nil,
                isCurrentCheck: generation.map { expected in { [weak self] in self?.voiceGeneration == expected } }
            )
            return VoiceRouterOutput(
                spokenReply: L10n.string("On it.", language: config.language),
                focusedThread: watched,
                threadToWatch: watched
            )
        }
    }

    private func handleUserTranscript(_ transcript: String) async {
        guard isSessionActive, let instance = connection.activeInstance else { return }
        let generation = voiceGeneration
        statusBanner = nil
        appendTurn(VoiceTurnRecord(role: .user, text: transcript, instanceName: instance.name, threadTitle: focusedThread?.title))
        state = .processing
        do {
            let output = try await routeVoice(
                transcript,
                destination: voiceDestination,
                instance: instance,
                settings: connection.settings,
                focus: focusedThread,
                generation: generation
            )
            guard generation == voiceGeneration, isSessionActive else { return }
            if output.startsNewConversation {
                focusedThread = nil
                voiceDestination = .new
                voiceRequestToWatch = nil
            }
            if let watched = output.threadToWatch { voiceRequestToWatch = watched.id }
            if let focus = output.focusedThread, focus.instanceId == connection.activeInstanceId {
                focusedThread = focus
                voiceDestination = .thread(focus.threadId)
            }
            let reply = output.spokenReply.trimmingCharacters(in: .whitespacesAndNewlines)
            if reply.isEmpty {
                beginListeningTurn()
            } else {
                appendTurn(VoiceTurnRecord(
                    role: .assistant,
                    text: reply,
                    instanceName: connection.activeInstance?.name,
                    threadTitle: focusedThread?.title
                ))
                speakAndResumeListening(reply)
            }
            Task { await onRefreshWorkspace?(true) }
        } catch {
            guard generation == voiceGeneration, isSessionActive else { return }
            statusBanner = error.localizedDescription
            recovery = .retry
            beginListeningTurn()
        }
    }

    func speakAndResumeListening(_ text: String) {
        state = .speaking
        let apiKey = connection.openAIAPIKey
        speechEngine.speak(
            text: text,
            settings: connection.settings,
            openAIAPIKey: apiKey.isEmpty ? nil : apiKey,
            allowInterruption: isSessionActive
        ) { [weak self] in
            guard let self else { return }
            if !self.announcementQueue.isEmpty {
                let next = self.announcementQueue.removeFirst()
                self.deliverAnnouncement(next)
                return
            }
            if self.isSessionActive {
                self.beginListeningTurn()
            } else {
                self.state = .idle
            }
        }
    }

    func enqueueOrSpeakAnnouncement(_ announcement: ThreadUpdateAnnouncement) {
        if state == .speaking || state == .processing || state == .transcribing || speechEngine.isCapturingSpeech {
            announcementQueue.append(announcement)
            return
        }
        deliverAnnouncement(announcement)
    }

    func deliverAnnouncement(_ announcement: ThreadUpdateAnnouncement) {
        speechEngine.stopListening()
        appendTurn(
            VoiceTurnRecord(
                role: .agentUpdate,
                text: announcement.spokenSummary,
                instanceName: announcement.watched.instanceName,
                threadTitle: announcement.watched.title
            )
        )
        speakAndResumeListening(announcement.spokenSummary)
    }

    func appendTurn(_ turn: VoiceTurnRecord) {
        turns.append(turn)
        if turns.count > 40 {
            turns.removeFirst(turns.count - 40)
        }
    }
}
