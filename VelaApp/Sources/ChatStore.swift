import Foundation
import Observation
import VelaCore

struct FrozenRoutineTaskLaunch: Equatable {
    let scope: RoutineTaskScope
    let taskIdentity: RoutineTaskIdentity
    let submittedVersion: Int
    let title: String
    let runtimeMode: T3RuntimeMode
    var receiptPersisted: Bool = false
    var confirmedThread: T3ThreadSummary?
}

struct RoutineTaskDraftState: Equatable {
    let taskIdentity: RoutineTaskIdentity
    var preparedVersion: Int
}

struct PendingSend: Identifiable {
    let id = UUID()
    let text: String
    let model: T3ModelSelection?
    var destination: ConversationDestination
    var attachments: [T3Attachment] = []
    var uploads: [T3UploadedAttachment] = []
    var error: String?
    var uncertain = false
    var routineTask: FrozenRoutineTaskLaunch? = nil
}

/// Place each conversation once. A completed reply can wait behind a question or a live run.
struct DaybookSections {
    var attention: [T3ThreadSummary] = []
    var running: [T3ThreadSummary] = []
    var pinned: [T3ThreadSummary] = []
    var replies: [T3ThreadSummary] = []
    var recent: [T3ThreadSummary] = []
    var settled: [T3ThreadSummary] = []

    init(threads: [T3ThreadSummary], todayID: String?, now: Date) {
        for thread in threads where thread.id != todayID {
            if thread.settled { settled.append(thread) }
            else if thread.needsAction { attention.append(thread) }
            else if thread.isActive { running.append(thread) }
            else if thread.pinned { pinned.append(thread) }
            else if thread.needsAttention(at: now) { replies.append(thread) }
            else { recent.append(thread) }
        }
    }
}

/// Manages assistant threads, search, active chat detail/pagination,
/// drafts, pending sends, thread organize actions, watched threads, and run states.
@MainActor
@Observable
public final class ChatStore {
    var chatRoute: ChatRoute? {
        didSet {
            guard chatRoute != oldValue else { return }
            chatRevision = UUID()
            activeChatDetail = nil
            chatError = nil
            isLoadingChat = false
            isLoadingEarlier = false
            selectedSummary = chatRoute?.destination.threadId.flatMap { summary(for: $0) }
        }
    }

    public var activeChatDetail: T3ThreadDetail?
    public var isLoadingChat: Bool = false
    var isLoadingEarlier = false
    var chatError: String?
    public var isRefreshingWorkspace: Bool = false
    public var workspaceError: String?

    public var assistantThreads: [T3ThreadSummary] = [] {
        didSet { resolveDailyDrafts() }
    }
    private var selectedSummary: T3ThreadSummary?
    private(set) var organizing = Set<String>()
    public var threadReplyPreviews: [String: String] = [:]
    var searchResults: [T3ThreadSummary] = []
    enum SearchPhase { case waiting, searching, complete, failed }
    private var searchTerm = ""
    private var searchPhase: SearchPhase = .waiting

    var pending: [ChatRoute: PendingSend] = [:]
    var drafts: [ChatRoute: String] = [:]
    var draftAttachments: [ChatRoute: [T3Attachment]] = [:]
    var taskDrafts: [ChatRoute: RoutineTaskDraftState] = [:]
    var routineTaskErrors: [ChatRoute: String] = [:]
    var routineTaskRecoveryNotices: [ChatRoute: String] = [:]
    private(set) var checkingPendingTaskRoutes: Set<ChatRoute> = []
    private(set) var abandoningPendingTaskRoutes: Set<ChatRoute> = []

    private func hasDraft(_ route: ChatRoute) -> Bool {
        drafts[route]?.isEmpty == false || draftAttachments[route]?.isEmpty == false
    }

    private var draftModels: [ChatRoute: T3ModelSelection] = [:]
    public var composerModelSelection: T3ModelSelection? {
        get { (chatRoute ?? todayRoute).flatMap { draftModels[$0] } }
        set {
            if let route = chatRoute ?? todayRoute { draftModels[route] = newValue }
        }
    }

    func modelSelection(for route: ChatRoute) -> T3ModelSelection? {
        draftModels[route]
    }

    func setModelSelection(_ selection: T3ModelSelection?, for route: ChatRoute) {
        draftModels[route] = selection
    }

    var runStates: [T3RunKey: RunState] = [:]
    var daybookRequests: [String: DaybookRequest] = [:]
    var daybookConfirmation: String?
    var runControlFeedback: String?
    public var watchedThreads: [WatchedThread] = []

    @ObservationIgnored let connection: ConnectionStore
    @ObservationIgnored let routineTasks: RoutineTaskStore?
    @ObservationIgnored var activeActivityRunKey: T3RunKey?
    @ObservationIgnored var dailyNow: () -> Date = Date.init
    @ObservationIgnored private var chatRevision = UUID()
    @ObservationIgnored private var syncID = UUID()
    @ObservationIgnored private var searchID = UUID()
    @ObservationIgnored private var previewVersions: [String: String] = [:]
    @ObservationIgnored private var openChatVersions: [String: String] = [:]
    @ObservationIgnored private var dailyInFlight = false
    @ObservationIgnored private var syncInFlightEpoch: UUID?
    @ObservationIgnored private var activeSyncTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSyncRerun = false
    @ObservationIgnored private var pendingSyncNonSilent = false

    @ObservationIgnored var onSelectChatTab: (() -> Void)?
    @ObservationIgnored var onRequestCompletionAlerts: (() -> Void)?
    @ObservationIgnored var onRefreshWorkspace: ((Bool) async -> Void)?
    @ObservationIgnored var onPollWatchedThreads: (() async -> Void)?
    @ObservationIgnored var isRoutineOutputThread: ((UUID, String) -> Bool)?
    @ObservationIgnored var routineTitleForID: ((String) -> String?)?

    init(connection: ConnectionStore, routineTasks: RoutineTaskStore? = nil) {
        self.connection = connection
        self.routineTasks = routineTasks
    }

    var activeChatThreadId: String? { chatRoute?.destination.threadId }

    public var todayDailyStreamThread: T3ThreadSummary? {
        let todayTitle = DailyStreamNaming.todayTitle(for: dailyNow())
        return assistantThreads.first(where: { !$0.settled && $0.title == todayTitle })
    }

    public var runningAssistantThreads: [T3ThreadSummary] {
        assistantThreads.filter { $0.isActive && !$0.needsAction }
    }

    var actionableCount: Int { assistantThreads.filter(\.needsAction).count }

    public var attentionThreads: [T3ThreadSummary] {
        let today = todayDailyStreamThread?.id
        let currentDate = dailyNow()
        return assistantThreads.filter { $0.needsAttention(at: currentDate) && $0.id != today }
    }

    /// The composer only sends a configuration change for an explicit override.
    var modelDefaultLabel: String {
        let language = connection.settings.language
        if let model = activeChatDetail?.model, !model.isEmpty {
            return L10n.string("Current · \(model)", language: language)
        }
        if activeChatThreadId != nil || ((chatRoute == nil || chatRoute?.destination == .today) && todayDailyStreamThread != nil) {
            return L10n.string("Current thread model", language: language)
        }
        if let saved = connection.settings.defaultModelSelection {
            return L10n.string("Default · \(saved.model)", language: language)
        }
        return L10n.string("Server default", language: language)
    }

    var todayRoute: ChatRoute? {
        guard let server = connection.activeInstance?.id else { return nil }
        let daily = ChatRoute(serverID: server, destination: .today,
                              dailyTitle: DailyStreamNaming.todayTitle(for: dailyNow()))
        guard pending[daily] == nil, let thread = todayDailyStreamThread else { return daily }
        return ChatRoute(serverID: server, destination: .thread(thread.id))
    }

    var todayDestination: ConversationDestination { todayRoute?.destination ?? .today }

    var earlierDailyDrafts: [ChatRoute] {
        let title = DailyStreamNaming.todayTitle(for: dailyNow())
        return Set(drafts.keys).union(draftAttachments.keys).union(pending.keys).filter {
            $0.serverID == connection.activeInstance?.id && $0.destination == .today && $0.dailyTitle != title
                && (hasDraft($0) || pending[$0] != nil)
        }.sorted { ($0.dailyTitle ?? "") < ($1.dailyTitle ?? "") }
    }

    private func resolveDailyDrafts() {
        guard let server = connection.activeInstance?.id else { return }
        let routes = Set(drafts.keys).union(draftAttachments.keys).union(draftModels.keys).union([chatRoute].compactMap { $0 })
        for source in routes where source.serverID == server && source.destination == .today && pending[source] == nil {
            guard let match = assistantThreads.first(where: { !$0.settled && $0.title == source.dailyTitle }) else { continue }
            let target = ChatRoute(serverID: server, destination: .thread(match.id))
            guard !hasDraft(target), pending[target] == nil else { continue }
            if let text = drafts.removeValue(forKey: source) { drafts[target] = text }
            if let files = draftAttachments.removeValue(forKey: source) { draftAttachments[target] = files }
            if let model = draftModels.removeValue(forKey: source) { draftModels[target] = model }
            if chatRoute == source { chatRoute = target }
        }
    }

    // MARK: - Activity Polling Registration

    func startObservingActivityRun(_ key: T3RunKey) {
        if let previous = activeActivityRunKey, previous != key {
            stopObservingActivityRun(previous)
        }
        activeActivityRunKey = key
    }

    func stopObservingActivityRun(_ key: T3RunKey) {
        if activeActivityRunKey == key {
            runStates[key]?.activity?.clearStepPreviews()
            activeActivityRunKey = nil
        }
    }

    // MARK: - Lifecycle & Reset

    func clearState(for serverId: UUID) {
        runStates = runStates.filter { $0.key.serverID != serverId }
        daybookRequests = daybookRequests.filter { $0.value.key.serverID != serverId }
        watchedThreads.removeAll { $0.instanceId == serverId }
        pending = pending.filter { $0.key.serverID != serverId }
        drafts = drafts.filter { $0.key.serverID != serverId }
        draftAttachments = draftAttachments.filter { $0.key.serverID != serverId }
        draftModels = draftModels.filter { $0.key.serverID != serverId }
        taskDrafts = taskDrafts.filter { $0.key.serverID != serverId }
        routineTaskErrors = routineTaskErrors.filter { $0.key.serverID != serverId }
        routineTaskRecoveryNotices = routineTaskRecoveryNotices.filter { $0.key.serverID != serverId }
        checkingPendingTaskRoutes = checkingPendingTaskRoutes.filter { $0.serverID != serverId }
        abandoningPendingTaskRoutes = abandoningPendingTaskRoutes.filter { $0.serverID != serverId }
        if activeActivityRunKey?.serverID == serverId {
            activeActivityRunKey = nil
        }
    }

    func resetForActivation() {
        runControlFeedback = nil
        daybookConfirmation = nil
        runStates.removeAll()
        daybookRequests.removeAll()
        activeActivityRunKey = nil
        syncID = UUID()
        searchID = UUID()
        isRefreshingWorkspace = false
        dailyInFlight = false
        chatRoute = nil
        activeChatDetail = nil
        assistantThreads = []
        threadReplyPreviews = [:]
        previewVersions = [:]
        openChatVersions = [:]
        syncInFlightEpoch = nil
        pendingSyncRerun = false
        pendingSyncNonSilent = false
        workspaceError = nil
        searchResults = []
        searchTerm = ""
        searchPhase = .waiting
        selectedSummary = nil
        organizing = []
        routineTaskErrors = [:]
        routineTaskRecoveryNotices = [:]
        checkingPendingTaskRoutes = []
        abandoningPendingTaskRoutes = []
    }

    func resetAll() {
        watchedThreads = []
        pending = [:]
        drafts = [:]
        draftAttachments = [:]
        draftModels = [:]
        taskDrafts = [:]
        routineTaskErrors = [:]
        routineTaskRecoveryNotices = [:]
        checkingPendingTaskRoutes = []
        abandoningPendingTaskRoutes = []
        chatError = nil
        resetForActivation()
    }

    // MARK: - Workspace Sync & Search

    func refreshWorkspace(
        silent: Bool = false,
        refreshRoutines: @escaping (_ silent: Bool, _ threadsFresh: Bool) async -> Void
    ) async {
        let epoch = connection.workspaceEpoch
        if syncInFlightEpoch == epoch, let existing = activeSyncTask {
            pendingSyncRerun = true
            if !silent { pendingSyncNonSilent = true }
            await existing.value
            return
        }

        syncInFlightEpoch = epoch
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var currentSilent = silent
            while true {
                await self.performWorkspaceSyncPass(silent: currentSilent, refreshRoutines: refreshRoutines)
                guard self.syncInFlightEpoch == epoch, self.pendingSyncRerun else { break }
                let nextNonSilent = self.pendingSyncNonSilent
                self.pendingSyncRerun = false
                self.pendingSyncNonSilent = false
                currentSilent = !nextNonSilent
            }
            if self.syncInFlightEpoch == epoch {
                self.syncInFlightEpoch = nil
                self.activeSyncTask = nil
            }
        }
        activeSyncTask = task
        await task.value
    }

    private func performWorkspaceSyncPass(
        silent: Bool,
        refreshRoutines: (_ silent: Bool, _ threadsFresh: Bool) async -> Void
    ) async {
        guard let instance = connection.activeInstance else {
            workspaceError = nil
            return
        }
        guard connection.isInstanceAuthorized(instance) else {
            workspaceError = nil
            return
        }

        let sync = UUID()
        syncID = sync
        if !silent { isRefreshingWorkspace = true }
        defer { if syncID == sync { isRefreshingWorkspace = false } }
        let client = connection.mcpClient(for: instance)
        do {
            let project = try await connection.resolveAssistantProjectId(for: instance, client: client)
            guard sync == syncID else { return }
            connection.assistantProjectId = project
            let scratch = connection.scratchIDs(for: instance)
            let all: [T3ThreadSummary] = project == nil && scratch.isEmpty
                ? [] : try await client.listThreads(projectId: project, limit: 40)
            guard sync == syncID else { return }
            let threads = all.filter { thread in
                if let project { return thread.projectId == project }
                return scratch.contains(thread.id)
            }
            workspaceError = nil
            assistantThreads = threads
            daybookRequests = daybookRequests.filter { id, request in
                threads.contains { $0.id == id && request.matches($0) }
            }
            for thread in threads where thread.isActive &&
                isRoutineOutputThread?(instance.id, thread.id) != true {
                if !watchedThreads.contains(where: {
                    $0.threadId == thread.id && $0.instanceId == instance.id &&
                    (thread.latestRunId == nil || $0.expectedRunId == thread.latestRunId)
                }) {
                    watchedThreads.append(WatchedThread(
                        instanceId: instance.id, instanceName: instance.name,
                        threadId: thread.id, title: thread.title, lastKnownStatus: thread.status,
                        expectedRunId: thread.latestRunId
                    ))
                }
            }

            if let id = activeChatThreadId, !isLoadingChat, let route = chatRoute {
                let summary = threads.first { $0.id == id }
                let freshVersion = summary.flatMap { s in
                    (s.updatedAt ?? s.latestRunId).map { "\($0):\(s.latestRunId ?? ""):\(s.status ?? "")" }
                }
                let detailMatchesList = silent
                    && activeChatDetail?.threadId == id
                    && summary != nil
                    && summary?.isActive == false && summary?.needsAction == false
                    && activeChatDetail?.latestRunId == summary?.latestRunId
                    && freshVersion != nil
                    && openChatVersions[id] == freshVersion
                if !detailMatchesList {
                    let revision = chatRevision
                    do {
                        let detail = try await client.readThread(threadId: id, limit: 40)
                        if revision == chatRevision, sync == syncID, chatRoute == route {
                            applyChatDetail(detail)
                            if let freshVersion { openChatVersions[id] = freshVersion }
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        let ns = error as NSError
                        Log.mcp.warning("Silent open-chat read failed thread=\(id, privacy: .private) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                    }
                }
            }
            let activeIDs = Set(threads.map(\.id))
            previewVersions = previewVersions.filter { activeIDs.contains($0.key) }
            openChatVersions = openChatVersions.filter { activeIDs.contains($0.key) }
            threadReplyPreviews = threadReplyPreviews.filter { activeIDs.contains($0.key) }
            await connection.refreshCapabilities(force: !silent)
            guard sync == syncID else { return }
            await refreshRoutines(silent, true)
            guard sync == syncID else { return }
            let previewDate = dailyNow()
            let targets = assistantThreads.filter {
                $0.isTodayDailyStream || $0.needsAttention(at: previewDate) ||
                    ($0.pinned && !$0.settled) || threadReplyPreviews[$0.id] != nil
            }
            for thread in targets where thread.id != activeChatThreadId || activeChatDetail == nil {
                guard sync == syncID, !Task.isCancelled else { return }
                // A question can be replaced without changing the thread status or pending count.
                let waiting = thread.needsAction && thread.status?.lowercased() != "failed"
                let version = waiting ? nil : (thread.updatedAt ?? thread.latestRunId).map { "\($0):\(thread.status ?? "")" }
                if let version, previewVersions[thread.id] == version { continue }
                do {
                    let detail = try await client.readPage(threadId: thread.id, limit: 4,
                                                           verifyingProjectId: waiting ? thread.projectId : nil)
                    guard sync == syncID, connection.activeInstance == instance else { return }
                    if waiting { trackRuns(detail, on: instance) }
                    threadReplyPreviews[thread.id] = detail.messages.last(where: \.isAssistant)?.text
                    previewVersions[thread.id] = version
                } catch is CancellationError {
                    return
                } catch {
                    if sync == syncID { daybookRequests[thread.id] = nil }
                    let ns = error as NSError
                    Log.mcp.warning("Preview read failed thread=\(thread.id, privacy: .private) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                }
            }
        } catch {
            if syncID == sync, !Task.isCancelled {
                if case T3OAuthError.sessionExpired = error {
                    connection.syncAuthState(for: instance.id)
                    workspaceError = nil
                    return
                }
                workspaceError = error.localizedDescription
                await refreshRoutines(silent, false)
            }
        }
    }

    func searchSnapshot(for term: String) -> (phase: SearchPhase, threads: [T3ThreadSummary]) {
        let local = assistantThreads.filter {
            $0.title.localizedCaseInsensitiveContains(term)
                || threadReplyPreviews[$0.id]
                    .map(RoutineTaskExtractor.displayText(from:))?
                    .localizedCaseInsensitiveContains(term) == true
        }
        // TextField changes can render before the replacement search task starts.
        guard term == searchTerm else { return (.waiting, local) }
        guard searchPhase == .complete else { return (searchPhase, local) }
        let known = Set(local.map(\.id))
        let additional = searchResults.compactMap { known.contains($0.id) ? nil : summary(for: $0.id) }
        return (.complete, local + additional)
    }

    func searchThreads(_ query: String) async {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = UUID()
        searchID = request
        searchResults = []
        searchTerm = term
        searchPhase = .waiting
        guard let instance = connection.activeInstance, !term.isEmpty, connection.isActiveInstanceConnected else { return }
        do {
            try await Task.sleep(for: .milliseconds(300))
            guard request == searchID, !Task.isCancelled else { return }
            searchPhase = .searching
            defer { if searchID == request && Task.isCancelled { searchPhase = .waiting } }
            let client = connection.mcpClient(for: instance)
            let project = try await connection.resolveAssistantProjectId(for: instance, client: client)
            guard request == searchID, !Task.isCancelled else { return }
            if project == nil && connection.scratchIDs(for: instance).isEmpty {
                searchPhase = .complete
                return
            }
            let results = try await client.searchThreads(query: term, projectId: project, limit: 50)
            guard request == searchID, !Task.isCancelled else { return }
            let scratch = connection.scratchIDs(for: instance)
            searchResults = results.filter { item in
                if let project { return item.projectId == project }
                return scratch.contains(item.id)
            }
            searchPhase = .complete
        } catch {
            if request == searchID, !Task.isCancelled {
                searchPhase = .failed
                if case T3OAuthError.sessionExpired = error {
                    connection.syncAuthState(for: instance.id)
                }
            }
        }
    }

    // MARK: - Navigation & Drafts

    public func openThreadInChat(_ threadId: String) {
        openChat(.thread(threadId))
    }

    func openChat(_ destination: ConversationDestination) {
        guard let instance = connection.activeInstance else { return }
        if case .routineTask(let taskId) = destination,
           let liveTask = routineTasks?.task(forID: taskId) {
            _ = openRoutineTask(liveTask)
            return
        }
        chatRoute = destination == .today ? todayRoute : ChatRoute(serverID: instance.id, destination: destination)
        onSelectChatTab?()
    }

    public func startNewChat() { openChat(.new) }

    public func openTodayStream() { openChat(todayDestination) }

    // MARK: - Scoped Routine Task Composer & Recovery

    @discardableResult
    public func openRoutineTask(_ task: RoutineTaskRecord) -> ChatRoute? {
        guard let server = connection.activeInstance,
              let scope = routineTasks?.activeScope,
              task.identity.scope == scope,
              let liveTask = routineTasks?.task(for: task.identity) else {
            return nil
        }
        if let linkedThreadId = liveTask.linkedThreadId {
            let route = ChatRoute(serverID: server.id, destination: .thread(linkedThreadId))
            chatRoute = route
            onSelectChatTab?()
            return route
        }
        let route = ChatRoute(serverID: server.id, destination: .routineTask(liveTask.id))
        if routineTasks?.pendingLaunch(for: liveTask.identity) == nil && pending[route] == nil {
            prepareRoutineTaskDraft(for: route, task: liveTask)
        }
        chatRoute = route
        onSelectChatTab?()
        return route
    }

    public func routineTaskRoute(for task: RoutineTaskRecord) -> ChatRoute? {
        guard let server = connection.activeInstance,
              let scope = routineTasks?.activeScope,
              task.identity.scope == scope else {
            return nil
        }
        return ChatRoute(serverID: server.id, destination: .routineTask(task.id))
    }

    public func hasPendingTaskDelivery(for task: RoutineTaskRecord) -> Bool {
        guard task.linkedThreadId == nil else { return false }
        if routineTasks?.pendingLaunch(for: task.identity) != nil { return true }
        if let route = routineTaskRoute(for: task), pending[route] != nil { return true }
        return false
    }

    public func hasTaskDraft(for task: RoutineTaskRecord) -> Bool {
        guard task.linkedThreadId == nil, !hasPendingTaskDelivery(for: task) else { return false }
        if let route = routineTaskRoute(for: task), taskDrafts[route] != nil || hasDraft(route) {
            return true
        }
        return task.hasDraft
    }

    public func stageSuggestionFollowUp(_ suggestion: RoutineTaskSuggestionRecord) throws {
        guard let server = connection.activeInstance,
              let scope = routineTasks?.activeScope,
              suggestion.suggestionID.scope == scope else {
            throw T3MCPError.invalidResponse(L10n.string(
                "Select an existing workspace before starting a follow-up.",
                language: connection.settings.language
            ))
        }
        if let seed = suggestion.suggestion.draftPrompt(language: connection.settings.language) {
            try stageDraft(seed, server: server)
        } else {
            let route = ChatRoute(serverID: server.id, destination: .new)
            guard pending[route] == nil, !hasDraft(route) else {
                throw T3MCPError.toolError(L10n.string(
                    "Finish your current new chat draft first.",
                    language: connection.settings.language
                ))
            }
            startNewChat()
        }
    }

    func routineTask(for route: ChatRoute) -> RoutineTaskRecord? {
        guard let taskId = route.destination.routineTaskId,
              let server = connection.activeInstance, server.id == route.serverID,
              let task = routineTasks?.task(forID: taskId) else {
            return nil
        }
        return task
    }

    func pendingTaskLaunchReceipt(for route: ChatRoute) -> RoutineTaskPendingLaunchReceipt? {
        guard let taskId = route.destination.routineTaskId,
              let server = connection.activeInstance, server.id == route.serverID else {
            return nil
        }
        return routineTasks?.pendingLaunch(forTaskID: taskId)
    }

    func routineTitle(for task: RoutineTaskRecord) -> String {
        let routineId = task.lastConfirmedSource.routineId
        if let title = routineTitleForID?(routineId)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        return routineId
    }

    func isRoutineTaskRouteUntouched(_ route: ChatRoute) -> Bool {
        taskDrafts[route] == nil
            && drafts[route] == nil
            && draftAttachments[route] == nil
            && draftModels[route] == nil
            && pending[route] == nil
    }

    func prepareRoutineTaskRoute(_ route: ChatRoute) {
        guard let liveTask = routineTask(for: route) else { return }
        if let linkedThreadId = liveTask.linkedThreadId {
            if chatRoute == route {
                chatRoute = ChatRoute(serverID: route.serverID, destination: .thread(linkedThreadId))
            }
            return
        }
        if routineTasks?.pendingLaunch(for: liveTask.identity) == nil && pending[route] == nil {
            prepareRoutineTaskDraft(for: route, task: liveTask)
        }
    }

    private func prepareRoutineTaskDraft(for route: ChatRoute, task: RoutineTaskRecord) {
        guard isRoutineTaskRouteUntouched(route),
              task.linkedThreadId == nil,
              task.triageState == .open,
              routineTasks?.pendingLaunch(for: task.identity) == nil else {
            return
        }
        let seed = task.draftPrompt(language: connection.settings.language) ?? ""
        drafts[route] = seed
        taskDrafts[route] = RoutineTaskDraftState(taskIdentity: task.identity, preparedVersion: task.version)
        _ = routineTasks?.stageDraft(identity: task.identity, version: task.version)
    }

    func isRoutineTaskDraftStale(for route: ChatRoute) -> Bool {
        guard let task = routineTask(for: route),
              let state = taskDrafts[route],
              task.linkedThreadId == nil,
              pendingTaskLaunchReceipt(for: route) == nil,
              pending[route] == nil else {
            return false
        }
        return state.preparedVersion != task.version
    }

    func keepRoutineTaskDraft(for route: ChatRoute) {
        guard let task = routineTask(for: route),
              task.linkedThreadId == nil,
              pendingTaskLaunchReceipt(for: route) == nil,
              pending[route] == nil else {
            return
        }
        taskDrafts[route] = RoutineTaskDraftState(taskIdentity: task.identity, preparedVersion: task.version)
        _ = routineTasks?.stageDraft(identity: task.identity, version: task.version)
        routineTaskErrors[route] = nil
    }

    func resetRoutineTaskPrompt(for route: ChatRoute) {
        guard let task = routineTask(for: route),
              task.linkedThreadId == nil,
              pendingTaskLaunchReceipt(for: route) == nil,
              pending[route] == nil else {
            return
        }
        let seed = task.draftPrompt(language: connection.settings.language) ?? ""
        drafts[route] = seed
        taskDrafts[route] = RoutineTaskDraftState(taskIdentity: task.identity, preparedVersion: task.version)
        _ = routineTasks?.stageDraft(identity: task.identity, version: task.version)
        routineTaskErrors[route] = nil
    }

    func isCheckingPendingTaskLaunch(_ route: ChatRoute) -> Bool {
        checkingPendingTaskRoutes.contains(route)
    }

    func isAbandoningPendingTaskLaunch(_ route: ChatRoute) -> Bool {
        abandoningPendingTaskRoutes.contains(route)
    }

    func isReadOnlyTaskRecovery(_ route: ChatRoute) -> Bool {
        pendingTaskLaunchReceipt(for: route) != nil && pending[route] == nil
    }

    func reviewChatForPendingLaunch() {
        chatRoute = nil
        onSelectChatTab?()
    }

    func stageDraft(_ prompt: String, server: T3InstanceConfig) throws {
        let route = ChatRoute(serverID: server.id, destination: .new)
        guard pending[route] == nil, !hasDraft(route) else {
            throw T3MCPError.toolError(L10n.string("Finish your current new chat draft first.", language: connection.settings.language))
        }
        drafts[route] = prompt
        startNewChat()
    }

    /// Stage the example in the real composer so editing, permissions and sending follow Chat.
    func openSetupDraft() {
        guard let server = connection.activeInstance, connection.isInstanceAuthorized(server),
              connection.workspaceCheck.canChat, let route = todayRoute else { return }
        if pending[route] == nil && !hasDraft(route) {
            drafts[route] = L10n.string("What can you help me with today?", language: connection.settings.language)
        }
        connection.leaveSetup()
        openTodayStream()
    }

    // MARK: - Reading & Pagination

    func applyChatDetail(_ detail: T3ThreadDetail, older: Bool = false) {
        guard detail.threadId == activeChatThreadId else { return }
        let previousReview = pendingReview
        activeChatDetail = activeChatDetail?.merging(detail, older: older) ?? detail
        // Discard the previous prompt before a replacement preview can be shown.
        if let review = pendingReview, review != previousReview, activeActivityRunKey != review.key {
            runStates[review.key]?.activity = nil
        }
        if let instance = connection.activeInstance { trackRuns(detail, on: instance, historical: older) }
        if !older {
            chatError = nil
            threadReplyPreviews[detail.threadId] = detail.messages.last(where: \.isAssistant)?.text
            if let summary = assistantThreads.first(where: { $0.id == detail.threadId }),
               let version = (summary.updatedAt ?? summary.latestRunId).map({ "\($0):\(summary.latestRunId ?? ""):\(summary.status ?? "")" }) {
                openChatVersions[detail.threadId] = version
            }
        }
    }

    func loadChat(_ route: ChatRoute, older: Bool = false) async {
        guard chatRoute == route, let id = route.destination.threadId, let instance = connection.activeInstance,
              instance.id == route.serverID, !isLoadingChat, !isLoadingEarlier else { return }
        let revision = chatRevision
        let cursor = older ? activeChatDetail?.earlierPosition : nil
        if older { isLoadingEarlier = true } else { isLoadingChat = true }
        chatError = nil
        defer {
            if revision == chatRevision {
                isLoadingChat = false
                isLoadingEarlier = false
            }
        }
        do {
            let detail = try await connection.mcpClient(for: instance).readPage(threadId: id, limit: 40, beforePosition: cursor)
            guard !Task.isCancelled, revision == chatRevision else { return }
            applyChatDetail(detail, older: older)
        } catch {
            if !Task.isCancelled, revision == chatRevision {
                if case T3OAuthError.sessionExpired = error {
                    connection.syncAuthState(for: instance.id)
                    return
                }
                chatError = error.localizedDescription
            }
        }
    }

    func fullMessage(_ message: T3ThreadMessage, route: ChatRoute) async throws -> String {
        guard route == chatRoute, let instance = connection.activeInstance, instance.id == route.serverID,
              let id = route.destination.threadId else { throw CancellationError() }
        let text = try await connection.mcpClient(for: instance).fullText(of: message, threadId: id)
        guard route == chatRoute else { throw CancellationError() }
        if let index = activeChatDetail?.messages.firstIndex(where: { $0.stableID == message.stableID }) {
            activeChatDetail?.messages[index] = T3ThreadMessage(
                itemId: message.itemId, role: message.role,
                text: text, createdAt: message.createdAt, position: message.position, runId: message.runId,
                attachmentNames: message.attachmentNames
            )
        }
        return text
    }

    private func resolveDailyStreamId(title: String, for instance: T3InstanceConfig, client: T3MCPClient) async throws -> String? {
        if let local = assistantThreads.first(where: { !$0.settled && $0.title == title }) {
            return local.id
        }
        let project = try await connection.resolveAssistantProjectId(for: instance, client: client)
        if project == nil && connection.scratchIDs(for: instance).isEmpty { return nil }
        let found = try await client.listThreads(projectId: project, titleContains: title, limit: 20)
        let scratch = connection.scratchIDs(for: instance)
        return found.first { thread in
            guard !thread.settled, thread.title == title else { return false }
            if let project { return thread.projectId == project }
            return scratch.contains(thread.id)
        }?.id
    }

    // MARK: - Sending & Dispatch

    func submit(_ text: String, to route: ChatRoute) {
        if route.destination.routineTaskId != nil {
            submitRoutineTask(text, to: route)
            return
        }
        let attachments = draftAttachments[route] ?? []
        guard route.serverID == connection.activeInstance?.id, pending[route] == nil,
              !attachments.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let id = route.destination.threadId {
            let fromFeed = chatRoute == nil && route == todayRoute
            guard fromFeed || (chatRoute == route && activeChatDetail?.threadId == id) else { return }
        }
        let model = draftModels[route]
        if chatRoute != route {
            chatRoute = route
            onSelectChatTab?()
        }
        let draft = PendingSend(text: text, model: model, destination: route.destination, attachments: attachments)
        draftAttachments[route] = nil
        pending[route] = draft
        drafts[route] = nil
        Task { await self.deliver(draft, route: route) }
    }

    private func submitRoutineTask(_ text: String, to route: ChatRoute) {
        let attachments = draftAttachments[route] ?? []
        guard route.serverID == connection.activeInstance?.id, pending[route] == nil,
              !attachments.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let taskId = route.destination.routineTaskId else { return }

        drafts[route] = text
        let language = connection.settings.language
        guard let instance = connection.activeInstance,
              instance.id == route.serverID,
              connection.isInstanceAuthorized(instance),
              let routineTasks,
              let context = routineTasks.captureContext() else {
            routineTaskErrors[route] = L10n.string(
                "Select an existing workspace before starting a task thread.",
                language: language
            )
            return
        }
        guard let task = routineTasks.task(forID: taskId), task.identity.scope == context.scope else {
            routineTaskErrors[route] = L10n.string(
                "This task is no longer available in the active workspace.",
                language: language
            )
            return
        }
        if task.linkedThreadId != nil {
            routineTaskErrors[route] = L10n.string(
                "This task already has a linked conversation.",
                language: language
            )
            return
        }
        if routineTasks.pendingLaunch(for: task.identity) != nil {
            routineTaskErrors[route] = L10n.string(
                "This task already has a pending launch. Check delivery before starting another.",
                language: language
            )
            return
        }
        guard task.triageState == .open else {
            routineTaskErrors[route] = L10n.string(
                "Reopen this task before starting a new conversation.",
                language: language
            )
            return
        }
        if let state = taskDrafts[route], state.preparedVersion != task.version {
            routineTaskErrors[route] = L10n.string(
                "This task changed since you prepared this draft. Choose Keep My Draft or Reset Prompt before sending.",
                language: language
            )
            return
        }

        let submittedVersion = taskDrafts[route]?.preparedVersion ?? task.version
        let frozenModel = draftModels[route] ?? connection.settings.defaultModelSelection
        let trimmedTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let frozenTitle = trimmedTitle.isEmpty ? "Vela" : trimmedTitle
        let frozen = FrozenRoutineTaskLaunch(
            scope: context.scope,
            taskIdentity: task.identity,
            submittedVersion: submittedVersion,
            title: frozenTitle,
            runtimeMode: instance.defaultRuntimeMode
        )
        let draft = PendingSend(
            text: text,
            model: frozenModel,
            destination: route.destination,
            attachments: attachments,
            routineTask: frozen
        )
        routineTaskErrors[route] = nil
        routineTaskRecoveryNotices[route] = nil
        pending[route] = draft
        Task { await self.deliverRoutineTask(draft, route: route) }
    }

    func resolveUnsent(_ route: ChatRoute, edit: Bool) {
        if route.destination.routineTaskId != nil {
            // Unresolved task launches require explicit abandonment with a duplicate warning before editing.
            if pendingTaskLaunchReceipt(for: route) != nil || pending[route]?.routineTask?.receiptPersisted == true {
                return
            }
        }
        guard route == chatRoute, let outgoing = pending[route], outgoing.error != nil else { return }
        pending[route] = nil
        draftModels[route] = edit ? outgoing.model : nil
        if edit {
            drafts[route] = outgoing.text
            draftAttachments[route] = outgoing.attachments
        }
        if !outgoing.uploads.isEmpty, let instance = connection.activeInstance, instance.id == route.serverID {
            let client = connection.mcpClient(for: instance)
            Task { await client.discardUploads(outgoing.uploads) }
        }
        resolveDailyDrafts()
    }

    func retry(_ route: ChatRoute) {
        guard var draft = pending[route], draft.error != nil, route == chatRoute else { return }
        if draft.destination.routineTaskId != nil {
            guard draft.routineTask?.receiptPersisted == true,
                  !checkingPendingTaskRoutes.contains(route),
                  !abandoningPendingTaskRoutes.contains(route) else { return }
            draft.error = nil
            routineTaskRecoveryNotices[route] = nil
            pending[route] = draft
            Task { await self.deliverRoutineTask(draft, route: route) }
            return
        }
        draft.error = nil
        pending[route] = draft
        Task { await self.deliver(draft, route: route) }
    }

    private func deliverRoutineTask(_ draft: PendingSend, route: ChatRoute) async {
        guard pending[route]?.id == draft.id, let frozen = pending[route]?.routineTask else { return }
        let language = connection.settings.language
        let epoch = connection.workspaceEpoch

        func abortBeforeReceipt(_ message: String?, discardUploads uploads: [T3UploadedAttachment] = [], client: T3MCPClient? = nil) async {
            if !uploads.isEmpty, let client {
                await client.discardUploads(uploads)
            }
            guard pending[route]?.id == draft.id else { return }
            pending[route] = nil
            if let message { routineTaskErrors[route] = message }
        }

        guard let routineTasks,
              let instance = connection.activeInstance,
              instance.id == route.serverID,
              connection.isInstanceAuthorized(instance),
              let context = routineTasks.captureContext(),
              context.scope == frozen.scope else {
            if frozen.receiptPersisted {
                pending[route]?.error = L10n.string(
                    "Workspace or account changed. Check delivery before retrying.",
                    language: language
                )
            } else {
                await abortBeforeReceipt(L10n.string(
                    "Select an existing workspace before starting a task thread.",
                    language: language
                ))
            }
            return
        }

        let client = connection.mcpClient(for: instance)

        // Retry only the local write once we have a verified conversation.
        if let confirmed = frozen.confirmedThread {
            do {
                try await finalizeConfirmedRoutineTaskLaunch(
                    route: route, instance: instance, clientRequestId: draft.id.uuidString,
                    thread: confirmed, context: context
                )
            } catch {
                guard pending[route]?.id == draft.id else { return }
                pending[route]?.error = error.localizedDescription
            }
            return
        }

        if !frozen.receiptPersisted {
            // 1. Recheck account, resolved project (never scratch), task version, link, and pending state before upload.
            do {
                let resolvedProject = try await connection.resolveAssistantProjectId(for: instance, client: client)
                guard pending[route]?.id == draft.id else { return }
                guard epoch == connection.workspaceEpoch,
                      connection.activeInstance == instance,
                      connection.isInstanceAuthorized(instance),
                      let liveContext = routineTasks.captureContext(),
                      liveContext.scope == frozen.scope,
                      let resolvedProject, resolvedProject == frozen.scope.projectId else {
                    await abortBeforeReceipt(L10n.string(
                        "Select an existing workspace before starting a task thread.",
                        language: language
                    ))
                    return
                }
                if let model = draft.model {
                    if connection.providerCapabilities.isEmpty {
                        await connection.refreshCapabilities()
                        guard pending[route]?.id == draft.id else { return }
                        guard epoch == connection.workspaceEpoch,
                              connection.activeInstance == instance,
                              routineTasks.activeScope == frozen.scope else {
                            await abortBeforeReceipt(L10n.string(
                                "Workspace or account changed. Review before sending.",
                                language: language
                            ))
                            return
                        }
                    }
                    guard model.isAvailable(in: connection.providerCapabilities) else {
                        await abortBeforeReceipt(L10n.string(
                            "The chosen model or effort is unavailable. Edit the message and select another model.",
                            language: language
                        ))
                        return
                    }
                }
                if let failureMessage = prelaunchTaskConflictMessage(for: frozen, in: routineTasks, language: language) {
                    await abortBeforeReceipt(failureMessage)
                    return
                }

                // 2. Upload attachments and freeze their uploaded IDs.
                var uploads = pending[route]?.uploads ?? []
                if uploads.isEmpty && !draft.attachments.isEmpty {
                    do {
                        for file in draft.attachments {
                            if let conflict = prelaunchTaskConflictMessage(for: frozen, in: routineTasks, language: language) {
                                await abortBeforeReceipt(conflict, discardUploads: uploads, client: client)
                                return
                            }
                            uploads.append(try await client.upload(file))
                            guard pending[route]?.id == draft.id,
                                  epoch == connection.workspaceEpoch,
                                  connection.activeInstance == instance,
                                  routineTasks.activeScope == frozen.scope else {
                                await client.discardUploads(uploads)
                                if pending[route]?.id == draft.id { pending[route] = nil }
                                return
                            }
                        }
                    } catch {
                        await abortBeforeReceipt(error.localizedDescription, discardUploads: uploads, client: client)
                        return
                    }
                    pending[route]?.uploads = uploads
                }

                // 3. Recheck scope, version, link, and pending state before persisting the receipt.
                guard epoch == connection.workspaceEpoch,
                      connection.activeInstance == instance,
                      connection.isInstanceAuthorized(instance),
                      let persistContext = routineTasks.captureContext(),
                      persistContext.scope == frozen.scope else {
                    await abortBeforeReceipt(
                        L10n.string("Workspace or account changed. Review before sending.", language: language),
                        discardUploads: uploads,
                        client: client
                    )
                    return
                }
                if let failureMessage = prelaunchTaskConflictMessage(for: frozen, in: routineTasks, language: language) {
                    await abortBeforeReceipt(failureMessage, discardUploads: uploads, client: client)
                    return
                }

                // 4. Persist scope, task ID, submitted version, and PendingSend.id BEFORE calling t3_thread_launch.
                _ = try await routineTasks.recordPendingLaunch(
                    identity: frozen.taskIdentity,
                    submittedVersion: frozen.submittedVersion,
                    clientRequestId: draft.id.uuidString,
                    context: persistContext
                )
                guard pending[route]?.id == draft.id else { return }
                pending[route]?.routineTask?.receiptPersisted = true
                pending[route]?.uncertain = true
            } catch {
                if case T3OAuthError.sessionExpired = error {
                    connection.syncAuthState(for: instance.id)
                }
                await abortBeforeReceipt(
                    error.localizedDescription,
                    discardUploads: pending[route]?.uploads ?? [],
                    client: client
                )
                return
            }
        } else {
            // In-memory Retry: verify the persisted receipt still matches and never fall back to scratch.
            do {
                let resolvedProject = try await connection.resolveAssistantProjectId(for: instance, client: client)
                guard pending[route]?.id == draft.id else { return }
                guard epoch == connection.workspaceEpoch,
                      connection.activeInstance == instance,
                      connection.isInstanceAuthorized(instance),
                      routineTasks.activeScope == frozen.scope,
                      let resolvedProject, resolvedProject == frozen.scope.projectId else {
                    pending[route]?.error = L10n.string(
                        "Workspace or account changed. Check delivery before retrying.",
                        language: language
                    )
                    return
                }
            } catch {
                guard pending[route]?.id == draft.id else { return }
                if case T3OAuthError.sessionExpired = error {
                    connection.syncAuthState(for: instance.id)
                }
                pending[route]?.error = error.localizedDescription
                return
            }
        }

        // A receipt write or project lookup may have suspended while the task changed.
        guard routineTasks.captureContext() == context,
              connection.activeInstance == instance, connection.isInstanceAuthorized(instance),
              let receipt = routineTasks.pendingLaunch(for: frozen.taskIdentity),
              receipt.clientRequestId == draft.id.uuidString,
              receipt.submittedVersion == frozen.submittedVersion,
              let live = routineTasks.task(for: frozen.taskIdentity),
              live.version == frozen.submittedVersion, live.triageState == .open,
              live.linkedThreadId == nil else {
            pending[route]?.error = L10n.string(
                "The pending launch receipt no longer matches. Check delivery or review Chat.",
                language: language
            )
            return
        }

        // 5. Launch with frozen payload, generateTitle: false, and same clientRequestId + uploaded attachment IDs.
        do {
            let uploads = pending[route]?.uploads ?? []
            let launched = try await client.launch(
                title: frozen.title,
                message: draft.text,
                projectId: frozen.scope.projectId,
                runtimeMode: frozen.runtimeMode,
                modelSelection: draft.model,
                generateTitle: false,
                clientRequestId: draft.id.uuidString,
                attachments: uploads
            )
            guard pending[route]?.id == draft.id else { return }

            // 6. Validate returned thread ID and project.
            guard let threadId = launched.threadId, Self.isValidThreadIdentifier(threadId) else {
                throw T3MCPError.invalidResponse(L10n.string("Launch was not confirmed.", language: language))
            }
            var verifiedDetail: T3ThreadDetail?
            if let returnedProject = launched.projectId {
                guard returnedProject == frozen.scope.projectId else {
                    throw T3MCPError.invalidResponse(L10n.string(
                        "The launched conversation belongs to a different workspace.",
                        language: language
                    ))
                }
            } else {
                verifiedDetail = try await client.readPage(threadId: threadId, limit: 1, verifyingProjectId: frozen.scope.projectId)
            }
            guard pending[route]?.id == draft.id else { return }
            let initialSettled = launched.settled ?? verifiedDetail?.settled
            let initialSettledAt = launched.settledAt ?? verifiedDetail?.settledAt
            let initialArchived = launched.archived ?? verifiedDetail?.archived
            let confirmed = T3ThreadSummary(
                id: threadId, title: frozen.title, status: verifiedDetail?.status ?? launched.status,
                projectId: frozen.scope.projectId, updatedAt: verifiedDetail?.updatedAt,
                settled: initialSettled, settledAt: initialSettledAt, archived: initialArchived,
                latestRunId: verifiedDetail?.latestRunId ?? launched.runId
            )
            pending[route]?.routineTask?.confirmedThread = confirmed
            try await finalizeConfirmedRoutineTaskLaunch(
                route: route, instance: instance, clientRequestId: draft.id.uuidString,
                thread: confirmed, context: context
            )
        } catch {
            guard pending[route]?.id == draft.id else { return }
            if case T3OAuthError.sessionExpired = error {
                connection.syncAuthState(for: instance.id)
            }
            if pending[route]?.routineTask?.confirmedThread != nil {
                let detail = L10n.string(
                    "The conversation was created, but Vela could not save the link on this device. Retry or Check Again to finish linking without starting another thread.",
                    language: language
                ) + " " + error.localizedDescription
                pending[route]?.error = detail
                routineTaskRecoveryNotices[route] = detail
            } else {
                let detail = L10n.string(
                    "Delivery unconfirmed. Check delivery or review Chat before retrying.",
                    language: language
                ) + " " + error.localizedDescription
                pending[route]?.error = detail
                routineTaskRecoveryNotices[route] = detail
            }
        }
    }

    private func prelaunchTaskConflictMessage(
        for frozen: FrozenRoutineTaskLaunch,
        in routineTasks: RoutineTaskStore,
        language: VoiceLanguage
    ) -> String? {
        guard let liveTask = routineTasks.task(for: frozen.taskIdentity) else {
            return L10n.string("This task is no longer available in the active workspace.", language: language)
        }
        if liveTask.linkedThreadId != nil {
            return L10n.string("This task already has a linked conversation.", language: language)
        }
        if routineTasks.pendingLaunch(for: frozen.taskIdentity) != nil {
            return L10n.string("This task already has a pending launch. Check delivery before starting another.", language: language)
        }
        if liveTask.triageState != .open {
            return L10n.string("Reopen this task before starting a new conversation.", language: language)
        }
        if liveTask.version != frozen.submittedVersion {
            return L10n.string(
                "This task changed since you prepared this draft. Choose Keep My Draft or Reset Prompt before sending.",
                language: language
            )
        }
        return nil
    }

    private func finalizeConfirmedRoutineTaskLaunch(
        route: ChatRoute,
        instance: T3InstanceConfig,
        clientRequestId: String,
        thread: T3ThreadSummary,
        context: RoutineTaskCommitContext
    ) async throws {
        guard let routineTasks, let receipt = pendingTaskLaunchReceipt(for: route),
              receipt.clientRequestId == clientRequestId,
              thread.projectId == context.scope.projectId else { throw RoutineTaskStoreError.staleContext }
        let outcome = try await routineTasks.confirmThreadLaunch(
            identity: receipt.taskIdentity,
            threadId: thread.id,
            submittedVersion: receipt.submittedVersion,
            assumedInitiallyUnsettled: thread.settledState == false && thread.archivedState != true,
            clientRequestId: clientRequestId,
            context: context
        )
        switch outcome {
        case .applied, .ignored(.noChange):
            break
        case .ignored:
            throw RoutineTaskStoreError.staleContext
        }

        if let current = pending[route], current.id.uuidString != clientRequestId { return }
        pending[route] = nil
        drafts[route] = nil
        draftAttachments[route] = nil
        draftModels[route] = nil
        taskDrafts[route] = nil
        routineTaskErrors[route] = nil
        routineTaskRecoveryNotices[route] = nil

        if connection.instances.contains(instance) {
            upsertWatchedThread(WatchedThread(
                instanceId: instance.id,
                instanceName: instance.name,
                threadId: thread.id,
                title: thread.title,
                lastKnownStatus: thread.status ?? "starting",
                expectedRunId: thread.latestRunId
            ))
            onRequestCompletionAlerts?()
        }
        if chatRoute == route {
            chatRoute = ChatRoute(serverID: instance.id, destination: .thread(thread.id))
        }
        await onRefreshWorkspace?(true)
    }

    /// Read-only launch recovery using `t3_thread_list` by `projectId` and `clientRequestId`.
    /// Works both in-memory and after app relaunch. Never auto-relaunches or matches by title.
    public func checkPendingTaskLaunch(for route: ChatRoute) async {
        guard !checkingPendingTaskRoutes.contains(route), !abandoningPendingTaskRoutes.contains(route),
              pending[route] == nil || pending[route]?.error != nil,
              let taskId = route.destination.routineTaskId,
              let routineTasks,
              let instance = connection.activeInstance,
              instance.id == route.serverID,
              connection.isInstanceAuthorized(instance),
              let context = routineTasks.captureContext(),
              let receipt = routineTasks.pendingLaunch(forTaskID: taskId),
              receipt.scope == context.scope else {
            return
        }

        let language = connection.settings.language
        checkingPendingTaskRoutes.insert(route)
        defer { checkingPendingTaskRoutes.remove(route) }
        routineTaskRecoveryNotices[route] = nil

        let client = connection.mcpClient(for: instance)
        do {
            if let outgoing = pending[route], outgoing.id.uuidString == receipt.clientRequestId,
               let confirmed = outgoing.routineTask?.confirmedThread {
                try await finalizeConfirmedRoutineTaskLaunch(
                    route: route, instance: instance, clientRequestId: receipt.clientRequestId,
                    thread: confirmed, context: context
                )
                return
            }
            let resolvedProject = try await connection.resolveAssistantProjectId(for: instance, client: client)
            guard routineTasks.captureContext() == context,
                  connection.activeInstance == instance,
                  let resolvedProject, resolvedProject == receipt.scope.projectId else {
                routineTaskRecoveryNotices[route] = L10n.string(
                    "Workspace or account changed. Reopen the task to check again.",
                    language: language
                )
                return
            }

            let lookup = try await client.lookupLaunchedThread(
                projectId: receipt.scope.projectId,
                clientRequestId: receipt.clientRequestId
            )
            guard routineTasks.captureContext() == context,
                  connection.activeInstance == instance,
                  routineTasks.pendingLaunch(for: receipt.taskIdentity)?.clientRequestId == receipt.clientRequestId else {
                return
            }

            switch lookup {
            case .matched(let summary):
                if pending[route]?.id.uuidString == receipt.clientRequestId {
                    pending[route]?.routineTask?.confirmedThread = summary
                }
                try await finalizeConfirmedRoutineTaskLaunch(
                    route: route, instance: instance, clientRequestId: receipt.clientRequestId,
                    thread: summary, context: context
                )

            case .notFound:
                let notice = L10n.string(
                    "No matching conversation was found yet. The earlier request may still be in flight. Check again or review Chat before abandoning.",
                    language: language
                )
                routineTaskRecoveryNotices[route] = notice
                if pending[route]?.id.uuidString == receipt.clientRequestId {
                    pending[route]?.error = notice
                }

            case .ambiguous(let count):
                let notice = L10n.string(
                    "Could not uniquely verify the launched conversation (\(count) candidates returned). Review Chat before deciding whether to abandon.",
                    language: language
                )
                routineTaskRecoveryNotices[route] = notice
                if pending[route]?.id.uuidString == receipt.clientRequestId {
                    pending[route]?.error = notice
                }
            }
        } catch {
            if case T3OAuthError.sessionExpired = error {
                connection.syncAuthState(for: instance.id)
            }
            let detail = error.localizedDescription
            routineTaskRecoveryNotices[route] = detail
            if pending[route]?.id.uuidString == receipt.clientRequestId {
                pending[route]?.error = detail
            }
        }
    }

    /// Explicitly abandons an unresolved pending launch receipt after the user acknowledges
    /// duplicate risk. Only after abandonment succeeds may the user edit and start a new request.
    public func abandonPendingTaskLaunch(for route: ChatRoute, editAfterAbandon: Bool) async {
        guard !abandoningPendingTaskRoutes.contains(route), !checkingPendingTaskRoutes.contains(route),
              pending[route] == nil || pending[route]?.error != nil,
              let taskId = route.destination.routineTaskId,
              let routineTasks,
              let instance = connection.activeInstance,
              instance.id == route.serverID,
              let context = routineTasks.captureContext(),
              let receipt = routineTasks.pendingLaunch(forTaskID: taskId),
              receipt.scope == context.scope else {
            return
        }

        abandoningPendingTaskRoutes.insert(route)
        defer { abandoningPendingTaskRoutes.remove(route) }

        do {
            try await routineTasks.abandonPendingLaunch(
                identity: receipt.taskIdentity,
                clientRequestId: receipt.clientRequestId,
                context: context
            )
        } catch {
            routineTaskRecoveryNotices[route] = error.localizedDescription
            if pending[route]?.id.uuidString == receipt.clientRequestId {
                pending[route]?.error = error.localizedDescription
            }
            return
        }

        let outgoing = pending.removeValue(forKey: route)
        routineTaskRecoveryNotices[route] = nil
        routineTaskErrors[route] = nil

        if let uploads = outgoing?.uploads, !uploads.isEmpty {
            let client = connection.mcpClient(for: instance)
            Task { await client.discardUploads(uploads) }
        }

        if editAfterAbandon {
            if drafts[route] == nil, let outgoing {
                drafts[route] = outgoing.text
                if !outgoing.attachments.isEmpty { draftAttachments[route] = outgoing.attachments }
            }
            if drafts[route] == nil, let liveTask = routineTasks.task(for: receipt.taskIdentity) {
                prepareRoutineTaskDraft(for: route, task: liveTask)
            }
        } else {
            drafts[route] = nil
            draftAttachments[route] = nil
            draftModels[route] = nil
            taskDrafts[route] = nil
            _ = routineTasks.clearDraft(identity: receipt.taskIdentity)
            if let liveTask = routineTasks.task(for: receipt.taskIdentity) {
                prepareRoutineTaskDraft(for: route, task: liveTask)
            }
        }
    }

    private static func isValidThreadIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    func deliver(_ draft: PendingSend, route: ChatRoute) async {
        // A queued send can outlive a credential change on the same server ID.
        guard pending[route]?.id == draft.id else { return }
        guard let instance = connection.activeInstance, instance.id == route.serverID else {
            pending[route]?.error = L10n.string("Server changed. Review before retrying.", language: connection.settings.language)
            return
        }
        do {
            let result = try await dispatch(
                draft.text, destination: draft.destination, instance: instance,
                model: draft.model, requestID: draft.id.uuidString, draftRoute: route
            )
            guard pending[route]?.id == draft.id else { return }
            pending[route] = nil
            draftModels[route] = nil
            onRequestCompletionAlerts?()
            if chatRoute == route {
                let target = ChatRoute(serverID: instance.id, destination: .thread(result.threadId))
                if route != target { chatRoute = target }
            }
            await onRefreshWorkspace?(true)
        } catch {
            guard pending[route]?.id == draft.id else { return }
            if case T3OAuthError.sessionExpired = error {
                connection.syncAuthState(for: instance.id)
            }
            if case T3MCPError.toolError = error {
                pending[route]?.uncertain = false
                if let uploads = pending[route]?.uploads, !uploads.isEmpty {
                    pending[route]?.uploads = []
                    let client = connection.mcpClient(for: instance)
                    Task { await client.discardUploads(uploads) }
                }
            }
            let uncertain = pending[route]?.uncertain == true
            let detail = uncertain
                ? L10n.string("Delivery unconfirmed. Check the conversation before retrying.", language: connection.settings.language) + " "
                : ""
            pending[route]?.error = detail + error.localizedDescription
        }
    }

    /// The caller owns focus. A successful write only registers the run for polling.
    func dispatch(
        _ text: String,
        destination: ConversationDestination,
        instance: T3InstanceConfig,
        model: T3ModelSelection?,
        requestID: String = UUID().uuidString,
        draftRoute: ChatRoute? = nil,
        enforceWorkspaceMatch: Bool = false,
        isCurrentCheck: (() -> Bool)? = nil
    ) async throws -> WatchedThread {
        guard destination.routineTaskId == nil else {
            throw T3MCPError.invalidResponse(L10n.string(
                "Task drafts must be sent from their task composer.",
                language: connection.settings.language
            ))
        }
        let epoch = connection.workspaceEpoch
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard epoch == connection.workspaceEpoch, instance == connection.activeInstance,
                  isCurrentCheck?() ?? true else { throw CancellationError() }
        }
        try checkCurrent()
        let client = connection.mcpClient(for: instance)
        let daily = destination == .today
        if daily {
            guard !dailyInFlight else {
                throw T3MCPError.toolError(L10n.string("Today’s conversation is still opening. Retry shortly.", language: connection.settings.language))
            }
            dailyInFlight = true
        }
        defer { if daily, epoch == connection.workspaceEpoch { dailyInFlight = false } }
        var target = destination.threadId
        // An unconfirmed launch must retry the same operation, even if Today now exists.
        let retryingLaunch = draftRoute.flatMap { pending[$0]?.uncertain } == true
        let dailyTitle = draftRoute?.dailyTitle ?? DailyStreamNaming.todayTitle(for: dailyNow())
        if daily && !retryingLaunch {
            target = try await resolveDailyStreamId(title: dailyTitle, for: instance, client: client)
        }
        try checkCurrent()
        let model = model ?? (target == nil ? connection.settings.defaultModelSelection : nil)
        if let model {
            if connection.providerCapabilities.isEmpty {
                await connection.refreshCapabilities()
                try checkCurrent()
            }
            guard model.isAvailable(in: connection.providerCapabilities) else {
                throw T3MCPError.toolError(L10n.string(
                    "The chosen model or effort is unavailable. Edit the message and select another model.",
                    language: connection.settings.language
                ))
            }
        }
        // Upload only after validating the destination. An ambiguous send must replay
        // the same attachment IDs as well as the same clientRequestId.
        func prepareSend() async throws -> [T3UploadedAttachment] {
            guard let route = draftRoute else { return [] }
            guard let draft = pending[route], draft.id.uuidString == requestID else { throw CancellationError() }
            if !draft.uploads.isEmpty { return draft.uploads }
            var uploads: [T3UploadedAttachment] = []
            do {
                for file in draft.attachments {
                    uploads.append(try await client.upload(file))
                    try checkCurrent()
                    guard pending[route]?.id == draft.id else { throw CancellationError() }
                }
            } catch {
                await client.discardUploads(uploads)
                throw error
            }
            pending[route]?.uploads = uploads
            pending[route]?.uncertain = true
            return uploads
        }

        let watched: WatchedThread
        if let id = target {
            if let draftRoute { pending[draftRoute]?.destination = .thread(id) }
            let detail: T3ThreadDetail
            if let existing = activeChatDetail, existing.threadId == id {
                detail = existing
            } else {
                detail = try await client.readThread(threadId: id, limit: 8)
            }
            try checkCurrent()
            if enforceWorkspaceMatch {
                guard let deliveredProject = detail.projectId,
                      deliveredProject == connection.cachedProjectId(for: instance.id) else {
                    throw T3MCPError.invalidResponse(L10n.string(
                        "The conversation is outside the selected workspace.",
                        language: connection.settings.language
                    ))
                }
            }
            if let model {
                _ = try await client.configureThread(threadId: id, modelSelection: model)
                try checkCurrent()
            }
            let previous = detail.messages.last(where: \.isAssistant)
            let uploads = try await prepareSend()
            let receipt = try await client.sendToThread(threadId: id, message: text, mode: "queue",
                                                        clientRequestId: requestID, attachments: uploads)
            if let draftRoute, pending[draftRoute]?.id.uuidString != requestID { throw CancellationError() }
            watched = WatchedThread(
                instanceId: instance.id, instanceName: instance.name, threadId: id,
                title: detail.title ?? "Vela", lastKnownStatus: "running",
                lastAnnouncedMessageCount: detail.messages.count, lastAnnouncedItemId: previous?.itemId,
                lastAnnouncedAssistantText: previous?.text, baselineRunId: detail.latestRunId,
                expectedRunId: T3MCPClient.runId(from: receipt)
            )
        } else {
            let project = try await connection.resolveAssistantProjectId(for: instance, client: client)
            try checkCurrent()
            let uploads = try await prepareSend()
            let subject = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = daily ? dailyTitle : (subject.isEmpty ? "Vela" : String(subject.prefix(48)))
            let launched = try await client.launch(
                title: title, message: text, projectId: project,
                runtimeMode: instance.defaultRuntimeMode, modelSelection: model, generateTitle: !daily,
                clientRequestId: requestID, attachments: uploads
            )
            if let draftRoute, pending[draftRoute]?.id.uuidString != requestID { throw CancellationError() }
            guard let id = launched.threadId else {
                throw T3MCPError.invalidResponse(L10n.string("Launch was not confirmed.", language: connection.settings.language))
            }
            try checkCurrent()
            if project == nil { connection.rememberScratch(id, for: instance) }
            if daily, epoch == connection.workspaceEpoch {
                assistantThreads.insert(T3ThreadSummary(
                    id: id, title: title, status: launched.status,
                    projectId: project, latestRunId: launched.runId
                ), at: 0)
            }
            watched = WatchedThread(
                instanceId: instance.id, instanceName: instance.name, threadId: id,
                title: daily ? title : launched.title, lastKnownStatus: launched.status, expectedRunId: launched.runId
            )
        }
        try checkCurrent()
        if connection.instances.contains(instance) { upsertWatchedThread(watched) }
        return watched
    }

    // MARK: - Thread Organization & Stopping

    func stopThread(_ thread: T3ThreadSummary) async {
        guard let instance = connection.activeInstance, let project = thread.projectId, let run = thread.latestRunId,
              assistantThreads.contains(where: { $0.id == thread.id && $0.projectId == project && $0.latestRunId == run })
        else {
            workspaceError = L10n.string("Couldn’t verify this run. Refresh the conversation.", language: connection.settings.language)
            return
        }
        let key = T3RunKey(serverID: instance.id, projectId: project, threadId: thread.id, runId: run)
        if runStates[key] == nil { runStates[key] = RunState(key: key) }
        await control(key, action: .interrupt)
        guard connection.activeInstance == instance else { return }
        runControlFeedback = runStates[key]?.notice
        await onPollWatchedThreads?()
    }

    func summary(for id: String) -> T3ThreadSummary? {
        assistantThreads.first { $0.id == id } ?? searchResults.first { $0.id == id }
            ?? (selectedSummary?.id == id ? selectedSummary : nil)
    }

    /// A deep link may target a conversation outside the recent list.
    func resolveSummary(for route: ChatRoute) async {
        guard chatRoute == route, let instance = connection.activeInstance, instance.id == route.serverID,
              let id = route.destination.threadId, summary(for: id) == nil,
              let detail = activeChatDetail, detail.threadId == id else { return }
        if detail.settled != nil || detail.archived != nil {
            selectedSummary = detail.threadSummary
            return
        }
        guard let title = detail.title else { return }
        let revision = chatRevision
        let matches = try? await connection.mcpClient(for: instance).listThreads(
            projectId: detail.projectId, titleContains: title, limit: 40
        )
        guard revision == chatRevision, chatRoute == route else { return }
        selectedSummary = matches?.first { $0.id == id && $0.projectId == detail.projectId }
    }

    func canArchiveThread(_ thread: T3ThreadSummary) -> Bool {
        guard thread.settledState == true, let instance = connection.activeInstance else { return false }
        return isRoutineOutputThread?(instance.id, thread.id) != true
    }

    func isThreadDisruptiveToAutoSettle(_ threadId: String, on serverId: UUID) -> Bool {
        guard connection.activeInstance?.id == serverId else { return true }
        if activeChatThreadId == threadId { return true }
        if organizing.contains(threadId) { return true }
        let route = ChatRoute(serverID: serverId, destination: .thread(threadId))
        return hasDraft(route) || pending[route] != nil
    }

    func applyAutoSettledReceipt(_ receipt: T3ThreadOrganizeReceipt, on serverId: UUID) {
        guard connection.activeInstance?.id == serverId else { return }
        func updated(_ row: T3ThreadSummary) -> T3ThreadSummary {
            guard row.id == receipt.threadId else { return row }
            var item = row
            item.settledState = true
            if let settledAt = receipt.settledAt { item.settledAt = settledAt }
            if let updatedAt = receipt.updatedAt { item.updatedAt = updatedAt }
            return item
        }
        assistantThreads = assistantThreads.map(updated)
        searchResults = searchResults.map(updated)
        selectedSummary = selectedSummary.map(updated)
        if activeChatDetail?.threadId == receipt.threadId {
            activeChatDetail?.settled = true
            if let settledAt = receipt.settledAt { activeChatDetail?.settledAt = settledAt }
            if let updatedAt = receipt.updatedAt { activeChatDetail?.updatedAt = updatedAt }
        }
    }

    @discardableResult
    public func organizeThread(_ threadId: String, action: T3ThreadOrganizeAction) async -> T3ThreadOrganizeResult {
        let language = connection.settings.language
        func fail(_ message: String) -> T3ThreadOrganizeResult {
            workspaceError = message
            if activeChatThreadId == threadId { chatError = message }
            return .failed(message)
        }

        let trimmedThreadId = threadId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedThreadId.isEmpty else {
            return fail(L10n.string("Missing conversation ID.", language: language))
        }
        guard let instance = connection.activeInstance, connection.isInstanceAuthorized(instance) else {
            return fail(L10n.string("Connect T3 Code before organizing conversations.", language: language))
        }
        guard organizing.insert(trimmedThreadId).inserted else {
            return .failed(L10n.string("Another action is already in progress for this conversation.", language: language))
        }
        let epoch = connection.workspaceEpoch
        let initialProject = connection.assistantProjectId
        func isCurrent() -> Bool {
            connection.workspaceEpoch == epoch && connection.activeInstance?.id == instance.id
                && connection.assistantProjectId == initialProject && connection.isInstanceAuthorized(instance)
        }
        defer { if connection.workspaceEpoch == epoch { organizing.remove(trimmedThreadId) } }

        let client = connection.mcpClient(for: instance)
        do {
            // 1. Resolve cached summary or load an uncached conversation by ID with project verification.
            let thread: T3ThreadSummary
            let verifiedProjectId: String?
            let isLinked = routineTasks?.activeReducerState?.tasksByID.values.contains {
                $0.linkedThreadId == trimmedThreadId
            } == true
            if let cached = summary(for: trimmedThreadId), !isLinked || cached.projectId != nil {
                if let expectedProject = connection.assistantProjectId,
                   let cachedProject = cached.projectId,
                   cachedProject != expectedProject {
                    return fail(L10n.string("The conversation belongs to a different workspace.", language: language))
                }
                thread = cached
                verifiedProjectId = cached.projectId ?? connection.assistantProjectId
            } else {
                var expectedProject = connection.assistantProjectId
                let isKnownScratch = connection.scratchIDs(for: instance).contains(trimmedThreadId)
                if expectedProject == nil && !isKnownScratch {
                    expectedProject = try await connection.resolveAssistantProjectId(for: instance, client: client)
                    guard isCurrent(), !Task.isCancelled else {
                        return .failed(L10n.string("Workspace or account changed.", language: language))
                    }
                    guard expectedProject != nil else {
                        return fail(L10n.string("Could not verify the conversation’s workspace.", language: language))
                    }
                }
                let detail = try await client.readPage(
                    threadId: trimmedThreadId,
                    limit: 1,
                    runLimit: 1,
                    verifyingProjectId: expectedProject
                )
                guard isCurrent(), !Task.isCancelled else {
                    return .failed(L10n.string("Workspace or account changed.", language: language))
                }
                thread = detail.threadSummary
                verifiedProjectId = detail.projectId ?? expectedProject
                if activeChatThreadId == trimmedThreadId {
                    selectedSummary = thread
                }
            }

            // 2. Preserve existing restrictions on archiving active or paused routine output threads.
            if action == .archive {
                if isRoutineOutputThread?(instance.id, trimmedThreadId) == true {
                    return fail(L10n.string("Routine output threads can’t be archived.", language: language))
                }
                guard thread.settledState == true else {
                    return fail(L10n.string("Settle this conversation before archiving it.", language: language))
                }
                // A routine can acquire its report thread after the menu was shown, or the thread may be uncached.
                // Scratch chats have no routine workspace. Never query the host's default.
                if let project = verifiedProjectId {
                    let routines = try await client.listScheduledTasks(projectId: project)
                    guard isCurrent(), !Task.isCancelled else {
                        return .failed(L10n.string("Workspace or account changed.", language: language))
                    }
                    let current = summary(for: trimmedThreadId) ?? thread
                    guard canArchiveThread(current) else {
                        return fail(L10n.string("Routine output threads can’t be archived.", language: language))
                    }
                    if routines.contains(where: { $0.boundThreadId == trimmedThreadId }) {
                        await onRefreshWorkspace?(false)
                        return fail(L10n.string("Routine output threads can’t be archived.", language: language))
                    }
                }
            }

            // 3. Capture scoped task context & actively handled versions before writing so a delayed
            //    settlement of an older version cannot settle a newer or reopened task.
            let capturedTaskContext = routineTasks?.captureContext()
            var capturedHandledVersions: [RoutineTaskIdentity: Int] = [:]
            if action == .settle,
               let capturedTaskContext,
               let projectId = verifiedProjectId,
               capturedTaskContext.scope.projectId == projectId,
               let reducer = routineTasks?.activeReducerState {
                for task in reducer.tasksByID.values
                    where task.linkedThreadId == trimmedThreadId && task.section == .inThread {
                    if let handledVersion = task.handledVersion {
                        capturedHandledVersions[task.identity] = handledVersion
                    }
                }
            }

            // 4. Execute and verify the T3 conversation organization action.
            let receipt = try await client.organizeThreadConfirmed(
                threadId: trimmedThreadId,
                action: action,
                verifyingProjectId: verifiedProjectId
            )
            guard isCurrent() else {
                return .failed(L10n.string("Workspace or account changed.", language: language))
            }

            func applyingAction(to row: T3ThreadSummary) -> T3ThreadSummary {
                var item = row
                if let updatedAt = receipt.updatedAt { item.updatedAt = updatedAt }
                switch action {
                case .archive:
                    item.archivedState = true
                    if let archivedAt = receipt.archivedAt { item.archivedAt = archivedAt }
                case .unarchive:
                    item.archivedState = false
                    item.archivedAt = nil
                case .pin:
                    item.pinned = true
                case .unpin:
                    item.pinned = false
                case .settle:
                    item.settledState = true
                    if let settledAt = receipt.settledAt { item.settledAt = settledAt }
                case .unsettle, .markUnread:
                    item.settledState = false
                    item.settledAt = nil
                }
                return item
            }

            let confirmedSummary = applyingAction(to: thread)

            func updated(_ row: T3ThreadSummary) -> T3ThreadSummary? {
                guard row.id == trimmedThreadId else { return row }
                if action == .archive { return nil }
                return applyingAction(to: row)
            }
            assistantThreads = assistantThreads.compactMap(updated)
            searchResults = searchResults.compactMap(updated)
            selectedSummary = selectedSummary.flatMap(updated)
            if (action == .settle || action == .archive), activeChatThreadId == trimmedThreadId {
                chatRoute = nil
            }
            workspaceError = nil

            if (action == .unsettle || action == .markUnread),
               let context = capturedTaskContext,
               let routineTasks,
               let runId = confirmedSummary.latestRunId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !runId.isEmpty,
               isRoutineOutputThread?(instance.id, trimmedThreadId) == true || routineTasks.hasBoundThread(trimmedThreadId) {
                try? await routineTasks.recordAutoSettledThread(
                    boundThreadId: trimmedThreadId,
                    runId: runId,
                    ordinal: nil,
                    context: context
                )
                guard isCurrent() else { return .confirmed(confirmedSummary) }
            }

            if isLinked, let context = capturedTaskContext, let routineTasks,
               action != .pin, action != .unpin,
               let snapshot = confirmedSummary.linkedThreadSnapshot(verifyingProjectId: context.scope.projectId) {
                do {
                    try await routineTasks.applyConfirmedOrganization(
                        snapshot, action: action, handledVersions: capturedHandledVersions, context: context
                    )
                } catch {
                    guard isCurrent() else { return .confirmed(confirmedSummary) }
                    // T3 already applied the action. Do not encourage repeating the remote write.
                    workspaceError = L10n.string(
                        "Conversation updated. Could not save the linked task on this device. Refresh to check its status.",
                        language: language
                    )
                    return .confirmed(confirmedSummary)
                }
            }

            await onRefreshWorkspace?(true)
            return .confirmed(confirmedSummary)
        } catch {
            guard isCurrent() else {
                return .failed(L10n.string("Workspace or account changed.", language: language))
            }
            if case T3OAuthError.sessionExpired = error {
                connection.syncAuthState(for: instance.id)
                return .failed(error.localizedDescription)
            }
            return fail(error.localizedDescription)
        }
    }

    func upsertWatchedThread(_ thread: WatchedThread) {
        if let idx = watchedThreads.firstIndex(where: { $0.id == thread.id }) {
            watchedThreads[idx] = thread
        } else {
            watchedThreads.append(thread)
        }
    }

    func removeWatchedThread(id: WatchedThread.ID) {
        watchedThreads.removeAll { $0.id == id }
    }
}
