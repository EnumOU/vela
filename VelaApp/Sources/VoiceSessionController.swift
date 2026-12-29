import Foundation
import Observation
import UIKit
import VelaCore

public enum AssistantTab: Int, Hashable {
    case chat = 0
    case tasks = 1
    case routines = 2
}

/// Lightweight top-level app coordinator composing the focused stores:
/// - `ConnectionStore`: servers, auth, capabilities, settings, setup & reset
/// - `ChatStore`: threads, search, detail/pagination, drafts, pending sends, run states
/// - `RoutinesStore`: scheduled routines inventory, CRUD, run history
/// - `RoutineTaskStore`: device-local task decisions, scoped links, cursors, and launch receipts
/// - `VoiceCoordinator`: modal voice mode, hands-free loop, inline TTS & briefings
/// - `WatchRelay`: WatchConnectivity relay & background task
///
/// Also owns the single unified watcher loop and cross-store lifecycle wiring.
@MainActor
@Observable
public final class VoiceSessionController {
    public var selectedTab: AssistantTab = .chat {
        didSet {
            if (selectedTab == .routines || selectedTab == .tasks) && oldValue != selectedTab {
                pendingRoutinesTabEntry = true
            }
        }
    }

    public let connection: ConnectionStore
    public let chat: ChatStore
    public let routinesStore: RoutinesStore
    public let routineTasks: RoutineTaskStore
    public let voice: VoiceCoordinator
    public let watch: WatchRelay
    @ObservationIgnored public let notificationManager: NotificationManager

    @ObservationIgnored private var watcherTask: Task<Void, Never>?
    @ObservationIgnored private var resetDrainTask: Task<Void, Never>?
    @ObservationIgnored private var resetAttempt: UInt64 = 0
    @ObservationIgnored private var hasRequestedNotifications = false
    @ObservationIgnored private var lastAutoSyncAt: Date = .distantPast
    @ObservationIgnored private(set) var consecutiveAutoSyncFailures: Int = 0
    @ObservationIgnored private var pendingRoutinesTabEntry = false
    @ObservationIgnored var now: () -> Date = Date.init {
        didSet {
            connection.now = now
            routinesStore.now = now
            routineTasks.now = now
        }
    }

    var currentAutoSyncInterval: TimeInterval {
        switch consecutiveAutoSyncFailures {
        case 0: return 15.0
        case 1: return 30.0
        default: return 60.0
        }
    }

    public init(
        secretStore: SecretStoreProtocol = KeychainStore(),
        session: URLSession = .shared,
        defaults: UserDefaults = .standard,
        notificationManager: NotificationManager? = nil,
        speechEngine: SpeechEngine? = nil,
        routineTaskPersistence: (any RoutineTaskPersistence)? = nil
    ) {
        self.notificationManager = notificationManager ?? NotificationManager()
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let persistence: any RoutineTaskPersistence = routineTaskPersistence
            ?? (runningTests ? InMemoryRoutineTaskPersistence() : FileRoutineTaskPersistence())

        let connection = ConnectionStore(secretStore: secretStore, session: session, defaults: defaults)
        let routinesStore = RoutinesStore(connection: connection)
        let routineTasks = RoutineTaskStore(connection: connection, persistence: persistence)
        let chat = ChatStore(connection: connection, routineTasks: routineTasks)
        let voice = VoiceCoordinator(
            connection: connection,
            chat: chat,
            routinesStore: routinesStore,
            speechEngine: speechEngine ?? SpeechEngine()
        )
        let watch = WatchRelay(connection: connection, chat: chat, voice: voice)

        self.connection = connection
        self.chat = chat
        self.routinesStore = routinesStore
        self.routineTasks = routineTasks
        self.voice = voice
        self.watch = watch

        wireStores()
        wireNotificationCallbacks()
        watch.wireWatchCallbacks(activateSession: !runningTests)
    }

    private func wireStores() {
        connection.onServerCleared = { [weak self] serverId in
            self?.chat.clearState(for: serverId)
            self?.routinesStore.clearState(for: serverId)
            self?.routineTasks.clearState(for: serverId)
        }
        connection.onServerActivated = { [weak self] server, continuingVoice in
            guard let self else { return }
            self.voice.resetForActivation(continuingVoice: continuingVoice)
            self.routinesStore.resetForActivation()
            self.routineTasks.resetForActivation()
            self.chat.resetForActivation()
            self.watch.resetForActivation()
            if server != nil, self.watcherTask == nil, self.watch.isActivated {
                self.startWatcherLoop()
            }
            let selection = self.connection.workspaceEpoch
            let verify = self.connection.panel == .connect && self.connection.isActiveInstanceConnected
            Task { [weak self] in
                guard let self, selection == self.connection.workspaceEpoch else { return }
                if verify {
                    await self.connection.finishConnection()
                    guard selection == self.connection.workspaceEpoch else { return }
                }
                await self.refreshWorkspace()
            }
        }
        connection.onSettingsSaved = { [weak self] languageOrEngineChanged in
            self?.watch.syncWatchState()
            self?.voice.handleSettingsChanged(languageOrEngineChanged: languageOrEngineChanged)
        }
        connection.onActiveInstanceSignedOut = { [weak self] in
            self?.chat.workspaceError = nil
            self?.chat.chatError = nil
            self?.chat.chatRoute = nil
            self?.routineTasks.resetForActivation()
        }

        chat.onSelectChatTab = { [weak self] in self?.selectedTab = .chat }
        chat.onRequestCompletionAlerts = { [weak self] in self?.requestCompletionAlertsIfNeeded() }
        chat.onRefreshWorkspace = { [weak self] silent in await self?.refreshWorkspace(silent: silent) }
        chat.onPollWatchedThreads = { [weak self] in await self?.pollWatchedThreads() }
        chat.isRoutineOutputThread = { [weak self] instanceId, threadId in
            self?.routinesStore.isOutputThread(threadId, on: instanceId) == true
        }
        chat.routineTitleForID = { [weak self] routineId in
            self?.routinesStore.routines.first(where: { $0.id == routineId })?.title
        }

        routinesStore.onStageDraft = { [weak self] prompt, server in
            guard let self else { return }
            try self.chat.stageDraft(prompt, server: server)
        }
        routinesStore.onRefreshTabEntry = { [weak self] in
            await self?.refreshForRoutinesTabEntry()
        }
        routinesStore.onRefreshManual = { [weak self] in
            await self?.refreshWorkspace(silent: false)
        }
        routinesStore.onLoadRoutineRuns = { [weak self] routine in
            guard let self else { throw CancellationError() }
            return try await self.loadRoutineRuns(for: routine)
        }

        routineTasks.canAutoSettleThread = { [weak self] serverId, threadId in
            guard let self else { return false }
            return !self.chat.isThreadDisruptiveToAutoSettle(threadId, on: serverId)
        }
        routineTasks.onThreadAutoSettled = { [weak self] serverId, receipt in
            self?.chat.applyAutoSettledReceipt(receipt, on: serverId)
        }

        voice.onDeliverQueuedAnnouncement = { [weak self] item in
            self?.enqueueOrDeliverAnnouncement(item)
        }
        voice.onRequestCompletionAlerts = { [weak self] in self?.requestCompletionAlertsIfNeeded() }
        voice.onRefreshWorkspace = { [weak self] silent in await self?.refreshWorkspace(silent: silent) }

        watch.onEnsureWatcherRunning = { [weak self] in
            if self?.watcherTask == nil { self?.startWatcherLoop() }
        }
        watch.onRefreshWorkspace = { [weak self] silent in await self?.refreshWorkspace(silent: silent) }
        watch.onPostBackgroundHandoffNotification = { [weak self] serverID, threadId, title, body in
            self?.notificationManager.postAssistantUpdate(
                serverID: serverID,
                threadId: threadId,
                title: title,
                body: body
            )
        }
    }

    private func wireNotificationCallbacks() {
        notificationManager.onOpenThread = { [weak self] serverID, threadId in
            guard let self, let instance = self.connection.instances.first(where: { $0.id == serverID }) else { return }
            self.connection.panel = nil
            if self.voice.isVoiceOverlayPresented { self.voice.closeVoiceMode() }
            if self.connection.activeInstanceId != serverID { self.connection.selectInstance(instance) }
            self.chat.openThreadInChat(threadId)
        }
    }

    // MARK: - App Lifecycle & Deep Links

    public func onAppAppear() {
        notificationManager.activate()
        watch.wireWatchCallbacks()
        startWatcherLoop()
        Task {
            await refreshWorkspace()
        }
        if connection.panel == nil && connection.settings.autoStartListening
            && !voice.isSessionActive && connection.isActiveInstanceConnected {
            voice.openVoiceMode(destination: .today)
        }
    }

    public func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == T3OAuthClient.defaultCallbackScheme else { return }
        if url.host?.lowercased() == "thread" {
            let threadId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !threadId.isEmpty, connection.activeInstance != nil {
                connection.panel = nil
                if voice.isVoiceOverlayPresented { voice.closeVoiceMode() }
                chat.openThreadInChat(threadId)
            }
        } else if url.host?.lowercased() == "voice", !voice.isVoiceOverlayPresented, connection.isActiveInstanceConnected {
            connection.panel = nil
            voice.openVoiceMode(destination: .today)
        }
    }

    public func refreshWorkspace(silent: Bool = false) async {
        lastAutoSyncAt = now()
        if !silent {
            consecutiveAutoSyncFailures = 0
        }
        // ChatStore reuses this callback for all passes of one coalesced refresh.
        let epoch = connection.workspaceEpoch
        var forcedHistoryRead = false
        await chat.refreshWorkspace(silent: silent) { [weak self] passSilent, threadsFresh in
            guard let self, epoch == self.connection.workspaceEpoch else { return }
            let tabEntry = self.consumePendingRoutinesTabEntry()
            let forceRoutines = !passSilent || self.selectedTab == .routines || self.selectedTab == .tasks || tabEntry
            await self.routinesStore.refreshRoutines(force: forceRoutines)
            guard threadsFresh, epoch == self.connection.workspaceEpoch,
                  let context = self.routineTasks.captureContext() else { return }
            if self.routinesStore.routinesError == nil, !self.routinesStore.isRefreshingRoutines {
                let trigger: RoutineTaskSyncTrigger
                if !passSilent && !forcedHistoryRead {
                    trigger = .explicitRefresh
                    forcedHistoryRead = true
                } else if tabEntry {
                    trigger = .tabEntry
                } else {
                    trigger = .silentRefresh
                }
                await self.routineTasks.syncRoutines(
                    self.routinesStore.routines,
                    threadSummaries: self.chat.assistantThreads,
                    trigger: trigger,
                    context: context
                )
            }
            guard epoch == self.connection.workspaceEpoch,
                  let linkedContext = self.routineTasks.captureContext(),
                  linkedContext == context else { return }
            await self.routineTasks.syncLinkedThreadStatuses(
                threadSummaries: self.chat.assistantThreads,
                forceReadAbsent: !passSilent,
                context: linkedContext
            )
        }
        guard epoch == connection.workspaceEpoch else { return }
        if chat.workspaceError != nil {
            consecutiveAutoSyncFailures = min(consecutiveAutoSyncFailures + 1, 4)
        } else {
            consecutiveAutoSyncFailures = 0
        }
    }

    private func consumePendingRoutinesTabEntry() -> Bool {
        guard pendingRoutinesTabEntry else { return false }
        pendingRoutinesTabEntry = false
        return true
    }

    func refreshForRoutinesTabEntry() async {
        pendingRoutinesTabEntry = false
        let epoch = connection.workspaceEpoch
        await routinesStore.refreshRoutines(force: true)
        guard epoch == connection.workspaceEpoch, !routinesStore.isRefreshingRoutines,
              routinesStore.routinesError == nil,
              let context = routineTasks.captureContext() else { return }
        await routineTasks.syncRoutines(
            routinesStore.routines,
            threadSummaries: chat.assistantThreads,
            trigger: .tabEntry,
            context: context
        )
    }

    public func refreshForTasksTabEntry() async {
        guard connection.isActiveInstanceConnected else { return }
        // A cached Chat summary may predate the latest task decision.
        pendingRoutinesTabEntry = true
        await refreshWorkspace(silent: true)
    }

    /// Feeds routine detail reads through the same coalesced, idempotent import path
    /// used by workspace refresh, keeping prior ordinary reports available in memory.
    private func loadRoutineRuns(for routine: T3ScheduledRoutine) async throws -> [T3RoutineRun] {
        guard let context = routineTasks.captureContext(),
              let current = routinesStore.currentRoutine(routine),
              current.projectId == context.scope.projectId,
              let boundThreadId = current.boundThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !boundThreadId.isEmpty else {
            throw CancellationError()
        }
        if let previousBound = routineTasks.activeReducerState?.routineStates[current.id]?.activeBoundThreadId,
           previousBound != boundThreadId {
            _ = try? await routineTasks.rebindRoutine(
                routineId: current.id,
                newBoundThreadId: boundThreadId,
                context: context
            )
        }
        let hint = chat.assistantThreads
            .first { $0.id == boundThreadId && $0.projectId == context.scope.projectId }
            .map { RoutineTaskThreadHint(summary: $0, inspectedAt: now()) }
        do {
            let history = try await routineTasks.ingestRoutineHistoryForDetail(
                for: current,
                threadHint: hint,
                context: context
            )
            return history.recentRuns
        } catch RoutineTaskStoreError.staleContext, RoutineTaskStoreError.scopeMismatch, RoutineTaskStoreError.noActiveScope {
            throw CancellationError()
        }
    }

    /// Clear this installation only. A durable marker prevents a partial wipe from
    /// reopening old accounts after a crash or a Keychain/file cleanup failure.
    func resetLocalState() {
        let servers = connection.beginReset()
        resetAttempt &+= 1
        let attempt = resetAttempt
        resetDrainTask?.cancel()
        resetDrainTask = nil

        let resetWriteGen = routineTasks.beginReset()
        watcherTask?.cancel()
        watcherTask = nil
        watch.resetAll()
        voice.resetAll()
        chat.resetAll()
        routinesStore.resetAll()
        hasRequestedNotifications = false
        pendingRoutinesTabEntry = false
        notificationManager.clearLocalNotifications()
        selectedTab = .chat
        connection.activate(nil)

        if routineTasks.hasInFlightWrite {
            connection.prepareResetCleanup()
            resetDrainTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let fileDeleted = await self.routineTasks.drainWritesAndDeleteForReset(
                    expectedResetGeneration: resetWriteGen
                )
                guard self.resetAttempt == attempt else { return }
                self.connection.finishReset(servers: servers, storageCleared: fileDeleted)
                self.resetDrainTask = nil
            }
        } else {
            let fileDeleted = routineTasks.deletePersistedFile()
            connection.finishReset(servers: servers, storageCleared: fileDeleted)
        }
    }

    func waitForPendingReset() async {
        await resetDrainTask?.value
    }

    private func requestCompletionAlertsIfNeeded() {
        guard watcherTask != nil, !hasRequestedNotifications, !chat.watchedThreads.isEmpty,
              !voice.isVoiceOverlayPresented, UIApplication.shared.applicationState == .active else { return }
        hasRequestedNotifications = true
        Task { _ = await notificationManager.requestAuthorization() }
    }

    // MARK: - Unified Watcher & Run Activity Polling Loop

    func stopWatcherLoop() {
        watcherTask?.cancel()
        watcherTask = nil
    }

    private func startWatcherLoop() {
        watcherTask?.cancel()
        watcherTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval: Double = self.watch.hasActiveRequests
                    ? 1.5
                    : max(3.0, self.connection.settings.pollIntervalSeconds)
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                await self.pollWatchedThreads()
                // Periodically sync thread list while foregrounded so threads settled in T3 Code
                // automatically settle in Vela without requiring a manual pull-to-refresh.
                if UIApplication.shared.applicationState == .active,
                   !self.chat.isRefreshingWorkspace,
                   self.now().timeIntervalSince(self.lastAutoSyncAt) >= self.currentAutoSyncInterval {
                    await self.refreshWorkspace(silent: true)
                }
            }
        }
    }

    func pollWatchedThreads() async {
        watch.expireTimedOutRequests()

        // Refresh the currently open RunActivityView via this single central watcher loop.
        if let activityKey = chat.activeActivityRunKey,
           chat.runStates[activityKey]?.progress.isTerminal != true {
            await chat.refreshRun(activityKey)
        }

        let snapshot = chat.watchedThreads
        guard !snapshot.isEmpty else { return }

        var anyFinished = false
        for watched in snapshot {
            guard let instance = connection.instances.first(where: { $0.id == watched.instanceId }) else { continue }
            let client = connection.mcpClient(for: instance)
            do {
                let detail = try await client.readThread(threadId: watched.threadId, limit: 12)
                guard !Task.isCancelled,
                      chat.watchedThreads.contains(watched), connection.instances.contains(instance) else { continue }
                let current = instance.id == connection.activeInstanceId
                if current && chat.activeChatThreadId == watched.threadId {
                    chat.applyChatDetail(detail)
                } else {
                    chat.trackRuns(detail, on: instance)
                }
                let context = chat.watchedThreads.count > 1 || (voice.focusedThread != nil && watched.id != voice.focusedThread?.id)
                let key = detail.projectId.flatMap { project in
                    (watched.expectedRunId ?? detail.latestRunId).map {
                        T3RunKey(serverID: instance.id, projectId: project, threadId: detail.threadId, runId: $0)
                    }
                }
                let announcement: ThreadUpdateAnnouncement?
                if let key, let progress = chat.runStates[key]?.progress,
                   detail.runStatuses?[key.runId] != nil || detail.pendingWorkCount != nil ||
                   detail.pendingRequestCount != nil || detail.pendingQuestionRequestIds != nil || detail.activeRunId != nil {
                    announcement = ThreadWatcherEvaluator.evaluate(
                        watched: watched, detail: detail,
                        language: connection.settings.language, includeContextPrefix: context, progress: progress
                    )
                } else {
                    announcement = ThreadWatcherEvaluator.evaluate(
                        watched: watched, detail: detail,
                        language: connection.settings.language, includeContextPrefix: context
                    )
                }
                if let announcement {
                    anyFinished = true
                    if announcement.isDoneWatching {
                        chat.removeWatchedThread(id: watched.id)
                    } else {
                        chat.upsertWatchedThread(announcement.watched)
                    }
                    if watched.instanceId == connection.activeInstanceId {
                        chat.threadReplyPreviews[watched.threadId] = detail.messages.last(where: \.isAssistant)?.text
                    }
                    enqueueOrDeliverAnnouncement(announcement)
                }
            } catch {
                for key in chat.runStates.keys where key.serverID == watched.instanceId &&
                    key.threadId == watched.threadId && key.runId == watched.expectedRunId {
                    chat.runStates[key]?.progress.disconnected()
                }
            }
        }

        if anyFinished {
            await refreshWorkspace()
        }
    }

    private func enqueueOrDeliverAnnouncement(_ announcement: ThreadUpdateAnnouncement) {
        let watched = announcement.watched
        guard !routinesStore.isOutputThread(watched.threadId, on: watched.instanceId) ||
              watched.id == voice.voiceRequestToWatch || watch.hasRequest(for: watched.id) else { return }
        // A follow-up or a different device can put mail in an otherwise ordinary thread.
        // Keep the lock-screen preview independent of the model's output.
        let notificationText = L10n.string("Your conversation has an update.", language: connection.settings.language)
        if (watched.expectedRunId ?? "").isEmpty {
            let item = announcement.watched
            if item.instanceId == connection.activeInstanceId, let request = watch.consumeRequest(for: item.id) {
                let message = L10n.string("Open Chat to read your update.", language: request.language)
                Task {
                    await watch.sendWatchFinalReply(
                        requestId: request.requestId, threadId: item.threadId,
                        language: request.language, text: message
                    )
                }
            } else if item.instanceId == connection.activeInstanceId, voice.isSessionActive, item.id == voice.voiceRequestToWatch {
                let summary = ThreadUpdateAnnouncement(
                    watched: item, spokenSummary: notificationText, isDoneWatching: announcement.isDoneWatching
                )
                voice.enqueueOrSpeakAnnouncement(summary)
            }
            if selectedTab != .chat || item.instanceId != connection.activeInstanceId || chat.activeChatThreadId != item.threadId {
                notificationManager.postAssistantUpdate(
                    serverID: item.instanceId, threadId: item.threadId, title: "Vela", body: notificationText
                )
            }
            return
        }
        guard announcement.watched.instanceId == connection.activeInstanceId else {
            notificationManager.postAssistantUpdate(
                serverID: announcement.watched.instanceId, threadId: announcement.watched.threadId,
                title: "Vela", body: notificationText
            )
            return
        }
        // If this thread was triggered from Apple Watch, synthesize & push the spoken reply back to the wrist.
        if let watchReq = watch.consumeRequest(for: announcement.watched.id) {
            voice.appendTurn(
                VoiceTurnRecord(
                    role: .agentUpdate,
                    text: announcement.spokenSummary,
                    instanceName: announcement.watched.instanceName,
                    threadTitle: announcement.watched.title
                )
            )
            Task {
                await watch.sendWatchFinalReply(
                    requestId: watchReq.requestId,
                    threadId: announcement.watched.threadId,
                    language: watchReq.language,
                    text: announcement.spokenSummary
                )
            }
            // Only mirror an iOS notification if the Watch is NOT actively on screen;
            // otherwise the mirrored notification chime interrupts Watch audio playback mid-sentence!
            if !watch.isWatchReachable {
                notificationManager.postAssistantUpdate(
                    serverID: announcement.watched.instanceId,
                    threadId: announcement.watched.threadId,
                    title: "Vela", body: notificationText
                )
            }
            return
        }

        // A foreground session is not permission to read unrelated typed
        // replies, including those that mention private workspace memory.
        if voice.isSessionActive && watched.id == voice.voiceRequestToWatch {
            voice.enqueueOrSpeakAnnouncement(announcement)
        } else {
            let isViewingThisChat = selectedTab == .chat && chat.activeChatThreadId == watched.threadId &&
                UIApplication.shared.applicationState == .active
            if !isViewingThisChat {
                notificationManager.postAssistantUpdate(
                    serverID: announcement.watched.instanceId,
                    threadId: announcement.watched.threadId,
                    title: "Vela", body: notificationText
                )
            }
        }
    }
}
