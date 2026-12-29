import Foundation
import Observation
import os
import VelaCore

// MARK: - Persistence Protocol & File Backing

public protocol RoutineTaskPersistence: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) async throws
    func delete() throws
}

public struct FileRoutineTaskPersistence: RoutineTaskPersistence, Sendable {
    public let fileURL: URL

    public static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport
            .appendingPathComponent("Vela", isDirectory: true)
            .appendingPathComponent("routine-tasks-v1.json", isDirectory: false)
    }

    public init(fileURL: URL = FileRoutineTaskPersistence.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public func load() throws -> Data? {
        do {
            return try Data(contentsOf: fileURL)
        } catch let error as NSError where Self.isMissingFileError(error) {
            return nil
        }
    }

    public func save(_ data: Data) async throws {
        let targetURL = fileURL
        try await Task.detached(priority: .utility) {
            let directory = targetURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(
                to: targetURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = targetURL
            try? mutableURL.setResourceValues(values)
        }.value
    }

    public func delete() throws {
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch let error as NSError where Self.isMissingFileError(error) {
            return
        }
    }

    private static func isMissingFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError {
            return true
        }
        return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    }
}

public final class InMemoryRoutineTaskPersistence: RoutineTaskPersistence, Sendable {
    private let storage = OSAllocatedUnfairLock<Data?>(initialState: nil)

    public init() {}

    public func load() throws -> Data? {
        storage.withLock { $0 }
    }

    public func save(_ data: Data) async throws {
        storage.withLock { $0 = data }
    }

    public func delete() throws {
        storage.withLock { $0 = nil }
    }
}

// MARK: - Persisted Metadata & Recovery Models

public struct RoutineTaskCommitContext: Equatable, Hashable, Sendable {
    public let scope: RoutineTaskScope
    public let workspaceEpoch: UUID

    public init(scope: RoutineTaskScope, workspaceEpoch: UUID) {
        self.scope = scope
        self.workspaceEpoch = workspaceEpoch
    }
}

public enum RoutineTaskStoreError: Error, LocalizedError, Equatable, Sendable {
    case noActiveScope
    case staleContext
    case scopeMismatch
    case taskNotFound
    case launchAlreadyLinkedOrPending
    case invalidRequestID
    case unreadableStorage

    public var errorDescription: String? {
        switch self {
        case .noActiveScope:
            return "No verified workspace is active for routine tasks."
        case .staleContext:
            return "The active workspace or account changed before routine task state could be saved."
        case .scopeMismatch:
            return "The routine task operation does not match the active workspace scope."
        case .taskNotFound:
            return "The routine task could not be found in the active workspace."
        case .launchAlreadyLinkedOrPending:
            return "This task already has a linked conversation or a pending launch."
        case .invalidRequestID:
            return "Invalid pending launch request identifier."
        case .unreadableStorage:
            return "The saved task data could not be read."
        }
    }
}

public struct RoutineTaskThreadHint: Equatable, Hashable, Codable, Sendable {
    public var latestRunId: String?
    public var updatedAt: String?
    public var status: String?
    public var inspectedAt: Date

    public init(
        latestRunId: String? = nil,
        updatedAt: String? = nil,
        status: String? = nil,
        inspectedAt: Date
    ) {
        self.latestRunId = latestRunId
        self.updatedAt = updatedAt
        self.status = status
        self.inspectedAt = inspectedAt
    }

    public init(summary: T3ThreadSummary, inspectedAt: Date) {
        self.init(
            latestRunId: Self.normalizedField(summary.latestRunId),
            updatedAt: Self.normalizedField(summary.updatedAt),
            status: Self.normalizedField(summary.status),
            inspectedAt: inspectedAt
        )
    }

    /// True only when all three change-hint fields are present.
    public var isComplete: Bool {
        Self.normalizedField(latestRunId) != nil
            && Self.normalizedField(updatedAt) != nil
            && Self.normalizedField(status) != nil
    }

    public func matchesFields(of other: RoutineTaskThreadHint) -> Bool {
        Self.normalizedField(latestRunId) == Self.normalizedField(other.latestRunId)
            && Self.normalizedField(updatedAt) == Self.normalizedField(other.updatedAt)
            && Self.normalizedField(status) == Self.normalizedField(other.status)
    }

    private static func normalizedField(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

public enum RoutineTaskSyncTrigger: Equatable, Sendable {
    case silentRefresh
    case explicitRefresh
    case tabEntry
}

public enum RoutineTaskRunOutcomeKind: String, Codable, Hashable, Sendable {
    case extracted
    case proseOnly = "prose_only"
    case malformedEnvelope = "malformed_envelope"
    case failed
}

public struct RoutineTaskBindingOutcome: Equatable, Hashable, Codable, Sendable {
    public let runId: String
    public let ordinal: Int?
    public let kind: RoutineTaskRunOutcomeKind
    public let coverage: RoutineTaskCoverage?
    public let issues: [String]
    public let failureDetail: String?
    public let skippedItemCount: Int
    public let conflictCount: Int
    public let recordedAt: Date

    public init(
        runId: String,
        ordinal: Int? = nil,
        kind: RoutineTaskRunOutcomeKind,
        coverage: RoutineTaskCoverage? = nil,
        issues: [String] = [],
        failureDetail: String? = nil,
        skippedItemCount: Int = 0,
        conflictCount: Int = 0,
        recordedAt: Date
    ) {
        self.runId = runId
        self.ordinal = ordinal
        self.kind = kind
        self.coverage = coverage
        self.issues = issues
        self.failureDetail = failureDetail
        self.skippedItemCount = skippedItemCount
        self.conflictCount = conflictCount
        self.recordedAt = recordedAt
    }

    init(observation: T3RoutineRunObservation, recordedAt: Date) {
        self.runId = observation.runId
        self.ordinal = observation.ordinal
        self.recordedAt = recordedAt
        switch observation.outcome {
        case .extracted(let envelope):
            self.kind = .extracted
            self.coverage = envelope.coverage
            self.issues = envelope.issues
            self.failureDetail = nil
            self.skippedItemCount = envelope.skippedItems.count
            self.conflictCount = envelope.conflicts.count
        case .proseOnly:
            self.kind = .proseOnly
            self.coverage = nil
            self.issues = []
            self.failureDetail = nil
            self.skippedItemCount = 0
            self.conflictCount = 0
        case .malformedEnvelope(let failure):
            self.kind = .malformedEnvelope
            self.coverage = nil
            self.issues = []
            self.failureDetail = Self.warningCode(for: failure)
            self.skippedItemCount = 0
            self.conflictCount = 0
        case .failed(let status):
            self.kind = .failed
            self.coverage = nil
            self.issues = []
            self.failureDetail = status
            self.skippedItemCount = 0
            self.conflictCount = 0
        }
    }

    public var hasWarning: Bool {
        switch kind {
        case .failed, .malformedEnvelope:
            return true
        case .proseOnly:
            return false
        case .extracted:
            return coverage != .complete || !issues.isEmpty || skippedItemCount > 0 || conflictCount > 0
        }
    }

    private static func warningCode(for failure: RoutineTaskExtractionFailure) -> String {
        switch failure {
        case .unclosedBlock: return "unclosed_block"
        case .nonTrailingBlock: return "non_trailing_block"
        case .multipleBlocks: return "multiple_blocks"
        case .malformedJSON: return "malformed_json"
        case .expectedObject: return "expected_object"
        case .missingField(let field): return "missing_field:\(field)"
        case .invalidField(let field): return "invalid_field:\(field)"
        case .unsupportedVersion(let version): return "unsupported_version:\(version)"
        }
    }
}

public struct RoutineTaskPersistedHistoryGap: Equatable, Hashable, Codable, Sendable {
    public let missingCursor: T3RoutineHistoryCursor
    public let earliestAvailableRunId: String?
    public let earliestAvailableOrdinal: Int?
    public let detectedAt: Date

    public init(
        missingCursor: T3RoutineHistoryCursor,
        earliestAvailableRunId: String? = nil,
        earliestAvailableOrdinal: Int? = nil,
        detectedAt: Date
    ) {
        self.missingCursor = missingCursor
        self.earliestAvailableRunId = earliestAvailableRunId
        self.earliestAvailableOrdinal = earliestAvailableOrdinal
        self.detectedAt = detectedAt
    }
}

/// Persisted delivery recovery receipt for a task launch.
/// Intentionally excludes draft prompt text, model choice, attachment bytes, and credentials.
public struct RoutineTaskPendingLaunchReceipt: Equatable, Hashable, Codable, Identifiable, Sendable {
    public var id: String { clientRequestId }
    public let clientRequestId: String
    public let taskIdentity: RoutineTaskIdentity
    public let submittedVersion: Int
    public let createdAt: Date
    public var lastCheckedAt: Date?

    public var scope: RoutineTaskScope { taskIdentity.scope }

    public init(
        clientRequestId: String,
        taskIdentity: RoutineTaskIdentity,
        submittedVersion: Int,
        createdAt: Date,
        lastCheckedAt: Date? = nil
    ) {
        self.clientRequestId = clientRequestId
        self.taskIdentity = taskIdentity
        self.submittedVersion = submittedVersion
        self.createdAt = createdAt
        self.lastCheckedAt = lastCheckedAt
    }
}

public struct RoutineTaskScopedLink: Equatable, Hashable, Codable, Sendable {
    public let taskIdentity: RoutineTaskIdentity
    public let threadId: String
    public let handledVersion: Int?
    public let availability: RoutineTaskLinkedThreadAvailability
    public let snapshot: RoutineTaskLinkedThreadSnapshot?

    public var scope: RoutineTaskScope { taskIdentity.scope }

    public init(
        taskIdentity: RoutineTaskIdentity,
        threadId: String,
        handledVersion: Int?,
        availability: RoutineTaskLinkedThreadAvailability,
        snapshot: RoutineTaskLinkedThreadSnapshot?
    ) {
        self.taskIdentity = taskIdentity
        self.threadId = threadId
        self.handledVersion = handledVersion
        self.availability = availability
        self.snapshot = snapshot
    }
}

public struct RoutineTaskHistoryCommitOutcome: Equatable, Sendable {
    public let appliedOutcomes: [RoutineTaskReductionOutcome]
    public let cursor: T3RoutineHistoryCursor?
    public let hasHistoryGap: Bool
    public let isComplete: Bool

    public init(
        appliedOutcomes: [RoutineTaskReductionOutcome],
        cursor: T3RoutineHistoryCursor?,
        hasHistoryGap: Bool,
        isComplete: Bool
    ) {
        self.appliedOutcomes = appliedOutcomes
        self.cursor = cursor
        self.hasHistoryGap = hasHistoryGap
        self.isComplete = isComplete
    }
}

public struct RoutineThreadAutoSettleRecord: Equatable, Hashable, Codable, Sendable {
    public let runId: String
    public let ordinal: Int?
    public let recordedAt: Date

    public init(runId: String, ordinal: Int? = nil, recordedAt: Date) {
        self.runId = runId
        self.ordinal = ordinal
        self.recordedAt = recordedAt
    }
}

public struct RoutineTaskScopedState: Equatable, Codable, Sendable {
    public var reducer: RoutineTaskReducerState
    public var cursors: [RoutineTaskBindingKey: T3RoutineHistoryCursor]
    public var outcomes: [RoutineTaskBindingKey: RoutineTaskBindingOutcome]
    public var bindingHints: [RoutineTaskBindingKey: RoutineTaskThreadHint]?
    public var autoSettledThreads: [String: RoutineThreadAutoSettleRecord]?
    public var historyGaps: [RoutineTaskBindingKey: RoutineTaskPersistedHistoryGap]
    public var pendingLaunches: [RoutineTaskIdentity: RoutineTaskPendingLaunchReceipt]

    public var scope: RoutineTaskScope { reducer.scope }

    public init(
        scope: RoutineTaskScope,
        reducer: RoutineTaskReducerState? = nil,
        cursors: [RoutineTaskBindingKey: T3RoutineHistoryCursor] = [:],
        outcomes: [RoutineTaskBindingKey: RoutineTaskBindingOutcome] = [:],
        bindingHints: [RoutineTaskBindingKey: RoutineTaskThreadHint] = [:],
        autoSettledThreads: [String: RoutineThreadAutoSettleRecord]? = nil,
        historyGaps: [RoutineTaskBindingKey: RoutineTaskPersistedHistoryGap] = [:],
        pendingLaunches: [RoutineTaskIdentity: RoutineTaskPendingLaunchReceipt] = [:]
    ) {
        self.reducer = reducer ?? RoutineTaskReducerState(scope: scope)
        self.cursors = cursors
        self.outcomes = outcomes
        self.bindingHints = bindingHints
        self.autoSettledThreads = autoSettledThreads
        self.historyGaps = historyGaps
        self.pendingLaunches = pendingLaunches
    }

    /// Strips ephemeral draft indicators and compacts archived display data
    /// while preserving archived mute keys and settled identity/revision state.
    func sanitizedForPersistence() -> RoutineTaskScopedState {
        var copy = self
        for (identity, var record) in copy.reducer.tasksByID {
            record.draftVersion = nil
            if record.triageState == .archived {
                record.compactArchivedDisplayData()
            }
            copy.reducer.tasksByID[identity] = record
        }
        return copy
    }
}

private struct RoutineTaskPersistenceDocument: Equatable, Codable, Sendable {
    static let currentVersion = 1
    let version: Int
    let scopes: [RoutineTaskScopedState]
}

private extension RoutineTaskRecord {
    mutating func compactArchivedDisplayData() {
        guard triageState == .archived else { return }
        draftVersion = nil
        handledVersion = nil
        handlingSawUnsettledThread = false
        isUpdated = false
        sourceConflict = nil
        linkedThreadSnapshot = nil
        source.title = ""
        source.summary = nil
        source.sourceURL = nil
    }
}

// MARK: - RoutineTaskStore

/// Device-local persistent store for routine-created tasks, decisions, scoped links,
/// sync cursors, and launch recovery receipts.
@MainActor
@Observable
public final class RoutineTaskStore {
    public static let fallbackInterval: TimeInterval = RoutinesStore.routinesTTL
    public static let maxFallbackReadsPerInterval = 2

    public var persistenceError: String?
    public var lastSyncError: String?
    public private(set) var isSyncingRoutines = false
    private var scopedStates: [RoutineTaskScope: RoutineTaskScopedState] = [:]

    private struct InFlightLinkedThreadKey: Hashable {
        let context: RoutineTaskCommitContext
        let threadId: String
    }

    private struct InFlightAutoSettleKey: Hashable {
        let context: RoutineTaskCommitContext
        let boundThreadId: String
    }

    private struct InFlightRoutineKey: Hashable {
        let scope: RoutineTaskScope
        let workspaceEpoch: UUID
        let routineId: String
        let boundThreadId: String
    }

    // A changed thread summary requires a fresh page even while a previous
    // batch is still using its copy of the same thread.
    private struct InFlightThreadKey: Hashable {
        let context: RoutineTaskCommitContext
        let boundThreadId: String
        let latestRunId: String?
        let updatedAt: String?
        let status: String?

        init(_ context: RoutineTaskCommitContext, _ threadId: String, _ hint: RoutineTaskThreadHint?) {
            self.context = context
            boundThreadId = threadId
            latestRunId = hint?.latestRunId
            updatedAt = hint?.updatedAt
            status = hint?.status
        }
    }

    private struct InFlightRoutineRead {
        let id: UUID
        let task: Task<IngestExecutionResult, Error>
        let hint: RoutineTaskThreadHint?
    }

    private struct ActiveThreadSession {
        let session: T3RoutineHistoryPageSession
        var activeCount: Int
    }

    private struct IngestExecutionResult: Sendable {
        let history: T3RoutineHistoryResult
        let storageError: (any Error)?
    }

    private struct BindingSyncStatus {
        var inspectedInSession = false
        var needsRetry = false
        var consecutiveFailures = 0
        var nextRetryAt: Date = .distantPast
        var lastFailedHint: RoutineTaskThreadHint?
    }

    private struct ScopeSyncState {
        let scope: RoutineTaskScope
        let workspaceEpoch: UUID
        var bindings: [RoutineTaskBindingKey: BindingSyncStatus] = [:]
        var knownBoundThreadByRoutine: [String: String] = [:]
        var lastFallbackAt: Date
        var fallbackRotationCursor: String?
    }

    @ObservationIgnored private let connection: ConnectionStore
    @ObservationIgnored private let persistence: any RoutineTaskPersistence
    @ObservationIgnored private var needsReload = false
    @ObservationIgnored private var writeQueueTail: Task<Void, Never>?
    @ObservationIgnored private var writeQueueToken: UInt64 = 0
    @ObservationIgnored private var inFlightWriteCount = 0
    @ObservationIgnored private var writeGeneration: UInt64 = 0
    @ObservationIgnored private var serverGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored private var inFlightRoutineReads: [InFlightRoutineKey: InFlightRoutineRead] = [:]
    private var inFlightLinkedThreadReads: [InFlightLinkedThreadKey: Task<RoutineTaskLinkedThreadAvailability, Never>] = [:]
    @ObservationIgnored private var inFlightAutoSettles: Set<InFlightAutoSettleKey> = []
    @ObservationIgnored private var activeThreadSessions: [InFlightThreadKey: ActiveThreadSession] = [:]
    @ObservationIgnored private var scopeSyncState: ScopeSyncState?
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var canAutoSettleThread: ((UUID, String) -> Bool)?
    @ObservationIgnored var onThreadAutoSettled: ((UUID, T3ThreadOrganizeReceipt) -> Void)?

    public init(
        connection: ConnectionStore,
        persistence: any RoutineTaskPersistence = FileRoutineTaskPersistence()
    ) {
        self.connection = connection
        self.persistence = persistence
        if !connection.resetIncomplete {
            loadPersistedState()
        }
    }

    // MARK: - Active Scope & Read Accessors

    public var activeScope: RoutineTaskScope? {
        connection.activeRoutineTaskScope
    }

    public var activeState: RoutineTaskScopedState? {
        guard let scope = activeScope else { return nil }
        return scopedStates[scope]
    }

    public var activeReducerState: RoutineTaskReducerState? {
        activeState?.reducer
    }

    /// Badge counts items in the active verified workspace's **Open** section only.
    /// Hidden (0) while signed out, unverified, or during incomplete reset.
    public var openBadgeCount: Int {
        activeReducerState?.openBadgeCount ?? 0
    }

    public var hasInFlightWrite: Bool {
        inFlightWriteCount > 0
    }

    public func captureContext() -> RoutineTaskCommitContext? {
        guard let scope = activeScope else { return nil }
        return RoutineTaskCommitContext(scope: scope, workspaceEpoch: connection.workspaceEpoch)
    }

    public func tasks(
        in section: RoutineTaskSection,
        now date: Date? = nil,
        calendar: Calendar = .current
    ) -> [RoutineTaskRecord] {
        activeReducerState?.tasks(in: section, now: date ?? now(), calendar: calendar) ?? []
    }

    public func task(for identity: RoutineTaskIdentity) -> RoutineTaskRecord? {
        guard identity.scope == activeScope else { return nil }
        return activeReducerState?.task(for: identity)
    }

    public func task(forID id: String) -> RoutineTaskRecord? {
        guard let reducer = activeReducerState else { return nil }
        return reducer.tasksByID.values.first { $0.id == id }
    }

    public func tasks(
        forRoutineId routineId: String,
        runId: String,
        boundThreadId: String? = nil,
        now date: Date? = nil,
        calendar: Calendar = .current
    ) -> [RoutineTaskRecord] {
        guard let reducer = activeReducerState else { return [] }
        let currentDate = date ?? now()
        let orderedOpen = reducer.tasks(in: .open, now: currentDate, calendar: calendar)
        let orderedInThread = reducer.tasks(in: .inThread, now: currentDate, calendar: calendar)
        let orderedSettled = reducer.tasks(in: .settled, now: currentDate, calendar: calendar)
        return (orderedOpen + orderedInThread + orderedSettled).filter { task in
            guard let provenance = task.routineProvenance[routineId],
                  provenance.latestRunId == runId else { return false }
            return boundThreadId == nil || provenance.boundThreadId == boundThreadId
        }
    }

    public func suggestions(forRoutineId routineId: String, runId: String? = nil) -> [RoutineTaskSuggestionRecord] {
        activeReducerState?.suggestions(forRoutineId: routineId, runId: runId) ?? []
    }

    public func cursor(for routineId: String, boundThreadId: String) -> T3RoutineHistoryCursor? {
        activeState?.cursors[RoutineTaskBindingKey(routineId: routineId, boundThreadId: boundThreadId)]
    }

    public func outcome(for routineId: String, boundThreadId: String) -> RoutineTaskBindingOutcome? {
        activeState?.outcomes[RoutineTaskBindingKey(routineId: routineId, boundThreadId: boundThreadId)]
    }

    public var activeOutcomes: [RoutineTaskBindingKey: RoutineTaskBindingOutcome] {
        activeState?.outcomes ?? [:]
    }

    public func threadHint(for routineId: String, boundThreadId: String) -> RoutineTaskThreadHint? {
        activeState?.bindingHints?[RoutineTaskBindingKey(routineId: routineId, boundThreadId: boundThreadId)]
    }

    public func autoSettledThreadRecord(for boundThreadId: String) -> RoutineThreadAutoSettleRecord? {
        activeState?.autoSettledThreads?[boundThreadId]
    }

    func hasBoundThread(_ threadId: String) -> Bool {
        guard let state = activeState else { return false }
        if state.autoSettledThreads?[threadId] != nil { return true }
        if state.cursors.keys.contains(where: { $0.boundThreadId == threadId }) { return true }
        if state.outcomes.keys.contains(where: { $0.boundThreadId == threadId }) { return true }
        if state.reducer.routineStates.values.contains(where: { $0.activeBoundThreadId == threadId }) { return true }
        return false
    }

    public func historyGap(for routineId: String, boundThreadId: String) -> RoutineTaskPersistedHistoryGap? {
        activeState?.historyGaps[RoutineTaskBindingKey(routineId: routineId, boundThreadId: boundThreadId)]
    }

    public var activeHistoryGaps: [RoutineTaskBindingKey: RoutineTaskPersistedHistoryGap] {
        activeState?.historyGaps ?? [:]
    }

    public func scopedLinks() -> [RoutineTaskScopedLink] {
        guard let reducer = activeReducerState else { return [] }
        return reducer.tasksByID.values
            .compactMap { task -> RoutineTaskScopedLink? in
                guard let threadId = task.linkedThreadId else { return nil }
                return RoutineTaskScopedLink(
                    taskIdentity: task.identity,
                    threadId: threadId,
                    handledVersion: task.handledVersion,
                    availability: task.linkedThreadAvailability,
                    snapshot: task.linkedThreadSnapshot
                )
            }
            .sorted { $0.taskIdentity.canonicalID < $1.taskIdentity.canonicalID }
    }

    public func pendingLaunch(for identity: RoutineTaskIdentity) -> RoutineTaskPendingLaunchReceipt? {
        guard identity.scope == activeScope else { return nil }
        return activeState?.pendingLaunches[identity]
    }

    public func pendingLaunch(forTaskID id: String) -> RoutineTaskPendingLaunchReceipt? {
        guard let launches = activeState?.pendingLaunches else { return nil }
        return launches.first { $0.key.canonicalID == id }?.value
    }

    public var pendingLaunches: [RoutineTaskPendingLaunchReceipt] {
        guard let launches = activeState?.pendingLaunches.values else { return [] }
        return launches.sorted {
            $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.clientRequestId < $1.clientRequestId
        }
    }

    // MARK: - Guarded History Read, Coalesced Sync & Atomic Commit

    /// Reads verified routine history from MCP and commits task changes, outcomes,
    /// and cursor atomically under the active scope and workspace epoch.
    /// Concurrent reads for the same scope and bound thread are coalesced.
    @discardableResult
    public func ingestRoutineHistory(
        for routine: T3ScheduledRoutine,
        mailboxContext: RoutineTaskMailboxContext = .singleMailboxRoutine,
        threadHint: RoutineTaskThreadHint? = nil,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> T3RoutineHistoryResult {
        let resolvedContext = try context ?? requireActiveContext()
        let execution = try await coalescedIngest(
            for: routine,
            mailboxContext: mailboxContext,
            threadHint: threadHint,
            context: resolvedContext,
            isFallbackOnly: false
        )
        if let storageError = execution.storageError {
            throw storageError
        }
        return execution.history
    }

    /// Single idempotent import path for routine detail reads (`RoutinesStore.routineRuns`).
    /// Coalesces with workspace refresh, imports verified observations, and preserves
    /// ephemeral ordinary reports even when the cursor is current or a local write fails.
    func ingestRoutineHistoryForDetail(
        for routine: T3ScheduledRoutine,
        mailboxContext: RoutineTaskMailboxContext = .singleMailboxRoutine,
        threadHint: RoutineTaskThreadHint? = nil,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> T3RoutineHistoryResult {
        let resolvedContext = try context ?? requireActiveContext()
        let execution = try await coalescedIngest(
            for: routine,
            mailboxContext: mailboxContext,
            threadHint: threadHint,
            context: resolvedContext,
            isFallbackOnly: false
        )
        return execution.history
    }

    /// Incrementally imports verified routine runs using `(latestRunId, updatedAt, status)`
    /// thread-list hints, rebinding checks, incomplete-read retries, and a bounded rotating
    /// fallback at the two-minute inventory interval for missing rows or incomplete hints.
    @discardableResult
    public func syncRoutines(
        _ routines: [T3ScheduledRoutine],
        threadSummaries: [T3ThreadSummary],
        trigger: RoutineTaskSyncTrigger,
        context: RoutineTaskCommitContext? = nil
    ) async -> Int {
        guard let resolvedContext = context ?? captureContext(),
              isCurrent(resolvedContext),
              let instance = connection.activeInstance,
              instance.id == resolvedContext.scope.serverId else {
            return 0
        }

        let currentTime = now()
        ensureSyncState(for: resolvedContext, at: currentTime)

        let projectId = resolvedContext.scope.projectId
        let boundRoutines = routines
            .filter { routine in
                guard routine.projectId == projectId,
                      let threadId = routine.boundThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !threadId.isEmpty else {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.id != rhs.id { return lhs.id < rhs.id }
                return (lhs.boundThreadId ?? "") < (rhs.boundThreadId ?? "")
            }

        guard !boundRoutines.isEmpty else {
            if trigger == .explicitRefresh || trigger == .tabEntry {
                lastSyncError = nil
            }
            return 0
        }

        var summaryByThreadId: [String: T3ThreadSummary] = [:]
        for summary in threadSummaries where summary.projectId == projectId {
            summaryByThreadId[summary.id] = summary
        }

        // Apply rebindRoutine whenever authoritative inventory moved a routine to a new thread.
        var reboundKeys = Set<RoutineTaskBindingKey>()
        var blockedByFailedRebind = Set<RoutineTaskBindingKey>()
        for routine in boundRoutines {
            guard isCurrent(resolvedContext) else { return 0 }
            let boundThreadId = routine.boundThreadId!.trimmingCharacters(in: .whitespacesAndNewlines)
            let newKey = RoutineTaskBindingKey(routineId: routine.id, boundThreadId: boundThreadId)
            let previousBound = activeReducerState?.routineStates[routine.id]?.activeBoundThreadId
                ?? scopeSyncState?.knownBoundThreadByRoutine[routine.id]
            if let previousBound, previousBound != boundThreadId {
                do {
                    let outcome = try await rebindRoutine(
                        routineId: routine.id,
                        newBoundThreadId: boundThreadId,
                        context: resolvedContext
                    )
                    if case .applied = outcome {
                        let oldKey = RoutineTaskBindingKey(routineId: routine.id, boundThreadId: previousBound)
                        dropInFlightRead(scope: resolvedContext.scope, epoch: resolvedContext.workspaceEpoch, key: oldKey)
                        mutateSyncState(for: resolvedContext, at: currentTime) { state in
                            state.bindings.removeValue(forKey: oldKey)
                            state.knownBoundThreadByRoutine[routine.id] = boundThreadId
                        }
                        reboundKeys.insert(newKey)
                    }
                } catch is CancellationError {
                    return 0
                } catch RoutineTaskStoreError.staleContext, RoutineTaskStoreError.scopeMismatch, RoutineTaskStoreError.noActiveScope {
                    return 0
                } catch {
                    blockedByFailedRebind.insert(newKey)
                    mutateSyncState(for: resolvedContext, at: currentTime) { state in
                        state.bindings[newKey, default: BindingSyncStatus()].needsRetry = true
                    }
                }
            } else {
                mutateSyncState(for: resolvedContext, at: currentTime) { state in
                    state.knownBoundThreadByRoutine[routine.id] = boundThreadId
                }
            }
        }

        guard isCurrent(resolvedContext), let syncState = scopeSyncState else { return 0 }

        struct PlannedRead {
            let routine: T3ScheduledRoutine
            let boundThreadId: String
            let hint: RoutineTaskThreadHint?
            let isFallbackOnly: Bool
        }

        let forceAll = trigger == .explicitRefresh || trigger == .tabEntry
        var immediateTargets: [PlannedRead] = []
        var fallbackCandidates: [(routine: T3ScheduledRoutine, boundThreadId: String, hint: RoutineTaskThreadHint?)] = []

        for routine in boundRoutines {
            let boundThreadId = routine.boundThreadId!.trimmingCharacters(in: .whitespacesAndNewlines)
            let bindingKey = RoutineTaskBindingKey(routineId: routine.id, boundThreadId: boundThreadId)
            if blockedByFailedRebind.contains(bindingKey) { continue }

            let summary = summaryByThreadId[boundThreadId]
            let liveHint = summary.map { RoutineTaskThreadHint(summary: $0, inspectedAt: currentTime) }
            let storedHint = threadHint(for: routine.id, boundThreadId: boundThreadId)
            let status = syncState.bindings[bindingKey] ?? BindingSyncStatus()

            let hasPersistedBindingState = cursor(for: routine.id, boundThreadId: boundThreadId) != nil
                || outcome(for: routine.id, boundThreadId: boundThreadId) != nil
                || historyGap(for: routine.id, boundThreadId: boundThreadId) != nil
            let observedBefore = status.inspectedInSession
                || hasPersistedBindingState
                || storedHint != nil

            let hintChanged: Bool = {
                guard let liveHint else { return false }
                guard let storedHint else { return true }
                return !storedHint.matchesFields(of: liveHint)
            }()
            let isNewHintSinceFailure: Bool = {
                guard let liveHint else { return false }
                guard let failedHint = status.lastFailedHint else { return true }
                return !liveHint.matchesFields(of: failedHint)
            }()

            let isRebound = reboundKeys.contains(bindingKey)
            let isFirstObservation = !observedBefore
            let isCompleteHint = liveHint?.isComplete == true

            if forceAll || isRebound {
                immediateTargets.append(PlannedRead(
                    routine: routine,
                    boundThreadId: boundThreadId,
                    hint: liveHint,
                    isFallbackOnly: false
                ))
            } else if hintChanged && isNewHintSinceFailure {
                immediateTargets.append(PlannedRead(
                    routine: routine,
                    boundThreadId: boundThreadId,
                    hint: liveHint,
                    isFallbackOnly: false
                ))
            } else if isFirstObservation || hintChanged || status.needsRetry {
                if currentTime >= status.nextRetryAt {
                    let fallbackOnly = !isFirstObservation && !hintChanged && !isCompleteHint && status.consecutiveFailures > 0
                    immediateTargets.append(PlannedRead(
                        routine: routine,
                        boundThreadId: boundThreadId,
                        hint: liveHint,
                        isFallbackOnly: fallbackOnly
                    ))
                }
            } else if !isCompleteHint {
                // Missing thread summary or incomplete hint: eligible for bounded 2-minute rotating fallback.
                if currentTime >= status.nextRetryAt {
                    fallbackCandidates.append((routine, boundThreadId, liveHint))
                }
            }
        }

        var plannedReads = immediateTargets
        if forceAll {
            mutateSyncState(for: resolvedContext, at: currentTime) { state in
                state.lastFallbackAt = currentTime
            }
        } else if !fallbackCandidates.isEmpty {
            let lastFallbackAt = scopeSyncState?.lastFallbackAt ?? currentTime
            if currentTime.timeIntervalSince(lastFallbackAt) >= Self.fallbackInterval {
                let batch = Self.selectFallbackBatch(
                    from: fallbackCandidates,
                    after: scopeSyncState?.fallbackRotationCursor,
                    limit: Self.maxFallbackReadsPerInterval
                )
                mutateSyncState(for: resolvedContext, at: currentTime) { state in
                    state.lastFallbackAt = currentTime
                    if let last = batch.last {
                        state.fallbackRotationCursor = last.routine.id
                    }
                }
                for item in batch {
                    plannedReads.append(PlannedRead(
                        routine: item.routine,
                        boundThreadId: item.boundThreadId,
                        hint: item.hint,
                        isFallbackOnly: true
                    ))
                }
            }
        }

        guard !plannedReads.isEmpty else { return 0 }

        isSyncingRoutines = true
        defer { isSyncingRoutines = false }

        // Keep one shared page session per bound thread for the entire sync batch so
        // multiple routines sharing a thread reuse fetched pages.
        let batchThreadKeys = Set(plannedReads.map {
            InFlightThreadKey(resolvedContext, $0.boundThreadId, $0.hint)
        })
        for key in batchThreadKeys {
            _ = acquireThreadSession(for: key)
        }
        defer {
            for key in batchThreadKeys {
                releaseThreadSession(for: key)
            }
        }

        var executedCount = 0
        var anyFailed = false
        for target in plannedReads {
            guard isCurrent(resolvedContext), !Task.isCancelled else { break }
            executedCount += 1
            do {
                let execution = try await coalescedIngest(
                    for: target.routine,
                    mailboxContext: .singleMailboxRoutine,
                    threadHint: target.hint,
                    context: resolvedContext,
                    isFallbackOnly: target.isFallbackOnly
                )
                if execution.storageError != nil || !execution.history.isComplete {
                    anyFailed = true
                } else if let summary = summaryByThreadId[target.boundThreadId],
                          let receipt = await autoSettleRoutineThreadIfEligible(
                              routine: target.routine,
                              boundThreadId: target.boundThreadId,
                              summary: summary,
                              history: execution.history,
                              context: resolvedContext
                          ) {
                    var updatedSummary = summary
                    updatedSummary.settledState = true
                    if let settledAt = receipt.settledAt { updatedSummary.settledAt = settledAt }
                    if let updatedAt = receipt.updatedAt { updatedSummary.updatedAt = updatedAt }
                    summaryByThreadId[target.boundThreadId] = updatedSummary
                }
            } catch is CancellationError {
                break
            } catch RoutineTaskStoreError.staleContext, RoutineTaskStoreError.scopeMismatch, RoutineTaskStoreError.noActiveScope {
                break
            } catch T3OAuthError.sessionExpired {
                connection.syncAuthState(for: instance.id)
                break
            } catch {
                anyFailed = true
                if isCurrent(resolvedContext) {
                    lastSyncError = error.localizedDescription
                }
            }
        }
        if !anyFailed && isCurrent(resolvedContext) {
            lastSyncError = nil
        }
        return executedCount
    }

    private func coalescedIngest(
        for routine: T3ScheduledRoutine,
        mailboxContext: RoutineTaskMailboxContext,
        threadHint: RoutineTaskThreadHint?,
        context: RoutineTaskCommitContext,
        isFallbackOnly: Bool
    ) async throws -> IngestExecutionResult {
        guard isCurrent(context) else { throw RoutineTaskStoreError.staleContext }
        guard let instance = connection.activeInstance,
              instance.id == context.scope.serverId,
              routine.projectId == context.scope.projectId,
              let rawBoundThreadId = routine.boundThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBoundThreadId.isEmpty else {
            throw RoutineTaskStoreError.scopeMismatch
        }
        let routineKey = InFlightRoutineKey(
            scope: context.scope,
            workspaceEpoch: context.workspaceEpoch,
            routineId: routine.id,
            boundThreadId: rawBoundThreadId
        )

        if let existing = inFlightRoutineReads[routineKey] {
            let result = try await existing.task.value
            guard isCurrent(context) else { throw RoutineTaskStoreError.staleContext }
            guard !Task.isCancelled else { throw CancellationError() }
            // If a newer hint arrived while the first read was in flight, run one follow-up pass.
            if let incomingHint = threadHint,
               !(existing.hint?.matchesFields(of: incomingHint) ?? false),
               incomingHint.inspectedAt >= (existing.hint?.inspectedAt ?? .distantPast),
               !(self.threadHint(for: routine.id, boundThreadId: rawBoundThreadId)?.matchesFields(of: incomingHint) ?? false) {
                return try await coalescedIngest(
                    for: routine,
                    mailboxContext: mailboxContext,
                    threadHint: incomingHint,
                    context: context,
                    isFallbackOnly: false
                )
            }
            return result
        }

        let threadKey = InFlightThreadKey(context, rawBoundThreadId, threadHint)
        let pageSession = acquireThreadSession(for: threadKey)

        let readID = UUID()
        let task = Task<IngestExecutionResult, Error> { @MainActor [self] in
            defer {
                if self.inFlightRoutineReads[routineKey]?.id == readID {
                    self.inFlightRoutineReads.removeValue(forKey: routineKey)
                }
                self.releaseThreadSession(for: threadKey)
            }
            return try await self.executeSingleIngest(
                for: routine,
                instance: instance,
                boundThreadId: rawBoundThreadId,
                mailboxContext: mailboxContext,
                threadHint: threadHint,
                context: context,
                pageSession: pageSession,
                isFallbackOnly: isFallbackOnly
            )
        }
        inFlightRoutineReads[routineKey] = InFlightRoutineRead(id: readID, task: task, hint: threadHint)
        return try await task.value
    }

    private func executeSingleIngest(
        for routine: T3ScheduledRoutine,
        instance: T3InstanceConfig,
        boundThreadId: String,
        mailboxContext: RoutineTaskMailboxContext,
        threadHint: RoutineTaskThreadHint?,
        context: RoutineTaskCommitContext,
        pageSession: T3RoutineHistoryPageSession,
        isFallbackOnly: Bool
    ) async throws -> IngestExecutionResult {
        let bindingKey = RoutineTaskBindingKey(routineId: routine.id, boundThreadId: boundThreadId)
        let existingCursor = cursor(for: routine.id, boundThreadId: boundThreadId)
        let client = connection.mcpClient(for: instance)

        let history: T3RoutineHistoryResult
        do {
            history = try await client.readRoutineHistory(
                for: routine,
                since: existingCursor,
                pageSession: pageSession
            )
        } catch {
            guard isCurrent(context) else { throw RoutineTaskStoreError.staleContext }
            if error is CancellationError { throw error }
            recordReadFailure(
                for: bindingKey,
                context: context,
                failedHint: threadHint,
                isFallbackOnly: isFallbackOnly,
                message: error.localizedDescription
            )
            throw error
        }

        guard isCurrent(context) else {
            throw RoutineTaskStoreError.staleContext
        }
        guard !Task.isCancelled else {
            throw CancellationError()
        }

        do {
            _ = try await commitHistoryResult(
                history,
                mailboxContext: mailboxContext,
                threadHint: threadHint,
                context: context
            )
        } catch let storeError as RoutineTaskStoreError where
            storeError == .staleContext || storeError == .scopeMismatch || storeError == .noActiveScope {
            throw storeError
        } catch is CancellationError {
            guard isCurrent(context) else { throw RoutineTaskStoreError.staleContext }
            throw CancellationError()
        } catch {
            // Storage write failure: keep cursor/tasks intact and mark immediately retryable.
            if isCurrent(context) {
                let currentTime = now()
                mutateSyncState(for: context, at: currentTime) { state in
                    var status = state.bindings[bindingKey] ?? BindingSyncStatus()
                    status.needsRetry = true
                    status.nextRetryAt = .distantPast
                    status.lastFailedHint = nil
                    state.bindings[bindingKey] = status
                }
            }
            return IngestExecutionResult(history: history, storageError: error)
        }

        if isCurrent(context) {
            recordPostCommitStatus(
                for: bindingKey,
                history: history,
                context: context,
                hint: threadHint,
                isFallbackOnly: isFallbackOnly
            )
        }
        return IngestExecutionResult(history: history, storageError: nil)
    }

    private func recordReadFailure(
        for bindingKey: RoutineTaskBindingKey,
        context: RoutineTaskCommitContext,
        failedHint: RoutineTaskThreadHint?,
        isFallbackOnly: Bool,
        message: String
    ) {
        let currentTime = now()
        lastSyncError = message
        mutateSyncState(for: context, at: currentTime) { state in
            var status = state.bindings[bindingKey] ?? BindingSyncStatus()
            if !isFallbackOnly {
                status.needsRetry = true
            }
            status.consecutiveFailures += 1
            status.lastFailedHint = failedHint
            let delay = isFallbackOnly
                ? Self.fallbackBackoff(failures: status.consecutiveFailures)
                : Self.retryBackoff(failures: status.consecutiveFailures)
            status.nextRetryAt = currentTime.addingTimeInterval(delay)
            state.bindings[bindingKey] = status
        }
    }

    private func recordPostCommitStatus(
        for bindingKey: RoutineTaskBindingKey,
        history: T3RoutineHistoryResult,
        context: RoutineTaskCommitContext,
        hint: RoutineTaskThreadHint?,
        isFallbackOnly: Bool
    ) {
        let currentTime = now()
        mutateSyncState(for: context, at: currentTime) { state in
            var status = state.bindings[bindingKey] ?? BindingSyncStatus()
            status.inspectedInSession = true
            switch history.incompleteRead {
            case nil:
                status.needsRetry = false
                status.consecutiveFailures = 0
                status.nextRetryAt = .distantPast
                status.lastFailedHint = nil
            case .pendingMetadata, .unfinishedRun:
                // Pending host metadata or an active run must retry on the next refresh even with unchanged hints.
                status.needsRetry = true
                status.consecutiveFailures = 0
                status.nextRetryAt = .distantPast
                status.lastFailedHint = nil
            case .transportFailure(_, let message), .incompleteMessage(_, _, let message):
                lastSyncError = message
                status.needsRetry = !isFallbackOnly || !history.observations.isEmpty
                status.consecutiveFailures += 1
                status.lastFailedHint = hint
                let delay = isFallbackOnly
                    ? Self.fallbackBackoff(failures: status.consecutiveFailures)
                    : Self.retryBackoff(failures: status.consecutiveFailures)
                status.nextRetryAt = currentTime.addingTimeInterval(delay)
            case .pageLimitReached:
                lastSyncError = L10n.string("Couldn’t load run history.", language: connection.settings.language)
                status.needsRetry = !isFallbackOnly
                status.consecutiveFailures += 1
                status.lastFailedHint = hint
                let delay = isFallbackOnly
                    ? Self.fallbackBackoff(failures: status.consecutiveFailures)
                    : Self.retryBackoff(failures: status.consecutiveFailures)
                status.nextRetryAt = currentTime.addingTimeInterval(delay)
            }
            state.bindings[bindingKey] = status
        }
    }

    private static func retryBackoff(failures: Int) -> TimeInterval {
        let shift = min(max(failures - 1, 0), 3)
        return min(30.0 * Double(1 << shift), 240.0)
    }

    private static func fallbackBackoff(failures: Int) -> TimeInterval {
        let shift = min(max(failures, 1), 3)
        return min(fallbackInterval * Double(1 << shift), 960.0)
    }

    private static func selectFallbackBatch(
        from candidates: [(routine: T3ScheduledRoutine, boundThreadId: String, hint: RoutineTaskThreadHint?)],
        after lastRoutineId: String?,
        limit: Int
    ) -> [(routine: T3ScheduledRoutine, boundThreadId: String, hint: RoutineTaskThreadHint?)] {
        guard !candidates.isEmpty, limit > 0 else { return [] }
        let startIndex: Int
        if let lastRoutineId,
           let idx = candidates.firstIndex(where: { $0.routine.id > lastRoutineId }) {
            startIndex = idx
        } else {
            startIndex = 0
        }
        let ordered = Array(candidates[startIndex...]) + Array(candidates[..<startIndex])
        return Array(ordered.prefix(limit))
    }

    private func ensureSyncState(for context: RoutineTaskCommitContext, at time: Date) {
        if scopeSyncState?.scope != context.scope || scopeSyncState?.workspaceEpoch != context.workspaceEpoch {
            scopeSyncState = ScopeSyncState(
                scope: context.scope,
                workspaceEpoch: context.workspaceEpoch,
                lastFallbackAt: time
            )
        }
    }

    private func mutateSyncState(
        for context: RoutineTaskCommitContext,
        at time: Date,
        _ body: (inout ScopeSyncState) -> Void
    ) {
        ensureSyncState(for: context, at: time)
        guard var state = scopeSyncState else { return }
        body(&state)
        scopeSyncState = state
    }

    private func acquireThreadSession(for key: InFlightThreadKey) -> T3RoutineHistoryPageSession {
        if var existing = activeThreadSessions[key] {
            existing.activeCount += 1
            activeThreadSessions[key] = existing
            return existing.session
        }
        let session = T3RoutineHistoryPageSession()
        activeThreadSessions[key] = ActiveThreadSession(session: session, activeCount: 1)
        return session
    }

    private func releaseThreadSession(for key: InFlightThreadKey) {
        guard var existing = activeThreadSessions[key] else { return }
        existing.activeCount -= 1
        if existing.activeCount <= 0 {
            activeThreadSessions.removeValue(forKey: key)
        } else {
            activeThreadSessions[key] = existing
        }
    }

    private func dropInFlightRead(scope: RoutineTaskScope, epoch: UUID, key: RoutineTaskBindingKey) {
        let routineKey = InFlightRoutineKey(
            scope: scope,
            workspaceEpoch: epoch,
            routineId: key.routineId,
            boundThreadId: key.boundThreadId
        )
        inFlightRoutineReads.removeValue(forKey: routineKey)
    }

    private func autoSettleRoutineThreadIfEligible(
        routine: T3ScheduledRoutine,
        boundThreadId: String,
        summary: T3ThreadSummary,
        history: T3RoutineHistoryResult,
        context: RoutineTaskCommitContext
    ) async -> T3ThreadOrganizeReceipt? {
        guard connection.settings.autoSettleRoutineThreads else { return nil }
        guard isCurrent(context), !Task.isCancelled,
              let instance = connection.activeInstance,
              instance.id == context.scope.serverId,
              connection.isInstanceAuthorized(instance) else {
            return nil
        }

        // (a) Active verified workspace, not settled/archived/active/needsAction, status == completed.
        guard summary.id == boundThreadId,
              summary.projectId == context.scope.projectId,
              !summary.settled,
              !summary.archived,
              !summary.isActive,
              !summary.needsAction,
              summary.status?.lowercased() == "completed",
              history.threadSettled != true,
              history.threadArchived != true else {
            return nil
        }

        // (b) & (c) Complete read, verified terminal success scheduler run, no newer manual turn.
        guard history.incompleteRead == nil,
              let latestTurn = history.latestTurn,
              latestTurn.isCleanTerminalSuccess,
              latestTurn.isThreadLatestTurn,
              summary.latestRunId?.trimmingCharacters(in: .whitespacesAndNewlines) == latestTurn.runId else {
            return nil
        }
        let bindingKey = RoutineTaskBindingKey(routineId: routine.id, boundThreadId: boundThreadId)
        if let storedOutcome = outcome(for: routine.id, boundThreadId: boundThreadId),
           storedOutcome.runId == latestTurn.runId,
           storedOutcome.kind != .extracted && storedOutcome.kind != .proseOnly {
            return nil
        }

        // (d) Never fight manual reopen (`unsettle`): only strictly newer verified runId may trigger.
        if let previous = autoSettledThreadRecord(for: boundThreadId) {
            if previous.runId == latestTurn.runId {
                return nil
            }
            if let previousOrdinal = previous.ordinal,
               let nextOrdinal = latestTurn.ordinal,
               nextOrdinal <= previousOrdinal {
                return nil
            }
        }

        // (e) Do not disrupt active reading, typing, pending sends, or manual organize actions.
        if let canAutoSettleThread, !canAutoSettleThread(instance.id, boundThreadId) {
            return nil
        }

        let inFlightKey = InFlightAutoSettleKey(context: context, boundThreadId: boundThreadId)
        guard inFlightAutoSettles.insert(inFlightKey).inserted else { return nil }
        defer { inFlightAutoSettles.remove(inFlightKey) }

        // (f) Idempotent & non-fatal: log failures without failing sync or surfacing noisy alerts.
        let client = connection.mcpClient(for: instance)
        do {
            let receipt = try await client.organizeThreadConfirmed(
                threadId: boundThreadId,
                action: .settle,
                verifyingProjectId: context.scope.projectId
            )
            guard isCurrent(context), !Task.isCancelled else { return nil }
            do {
                try await recordAutoSettledThread(
                    boundThreadId: boundThreadId,
                    runId: latestTurn.runId,
                    ordinal: latestTurn.ordinal,
                    updatedAt: receipt.updatedAt,
                    bindingKey: bindingKey,
                    context: context
                )
            } catch {
                let ns = error as NSError
                Log.storage.warning("Auto-settle persistence failed thread=\(boundThreadId, privacy: .private) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
            guard isCurrent(context) else { return nil }
            onThreadAutoSettled?(instance.id, receipt)
            return receipt
        } catch is CancellationError {
            return nil
        } catch T3OAuthError.sessionExpired {
            connection.syncAuthState(for: instance.id)
            return nil
        } catch {
            let ns = error as NSError
            Log.mcp.warning("Auto-settle failed for routine thread=\(boundThreadId, privacy: .private) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            return nil
        }
    }

    func recordAutoSettledThread(
        boundThreadId: String,
        runId: String,
        ordinal: Int?,
        updatedAt: String? = nil,
        bindingKey: RoutineTaskBindingKey? = nil,
        context: RoutineTaskCommitContext
    ) async throws {
        let trimmedThreadId = boundThreadId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRunId = runId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedThreadId.isEmpty, !trimmedRunId.isEmpty else { return }
        let recordedAt = now()
        _ = try await commitScopedMutation(context: context) { state in
            let original = state
            if state.autoSettledThreads == nil { state.autoSettledThreads = [:] }
            let existing = state.autoSettledThreads?[trimmedThreadId]
            let shouldUpdateRecord: Bool = {
                guard let existing else { return true }
                if existing.runId == trimmedRunId {
                    return existing.ordinal == nil && ordinal != nil
                }
                if let prevOrd = existing.ordinal, let nextOrd = ordinal, nextOrd < prevOrd {
                    return false
                }
                return true
            }()
            if shouldUpdateRecord {
                state.autoSettledThreads?[trimmedThreadId] = RoutineThreadAutoSettleRecord(
                    runId: trimmedRunId,
                    ordinal: ordinal ?? (existing?.runId == trimmedRunId ? existing?.ordinal : nil),
                    recordedAt: recordedAt
                )
            }
            if let bindingKey,
               let updatedAt = updatedAt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !updatedAt.isEmpty,
               var hint = state.bindingHints?[bindingKey],
               hint.latestRunId == trimmedRunId {
                hint.updatedAt = updatedAt
                hint.inspectedAt = max(hint.inspectedAt, recordedAt)
                state.bindingHints?[bindingKey] = hint
            }
            return (commit: state != original, result: ())
        }
    }

    private func clearTransientSyncState(for serverId: UUID? = nil) {
        if let serverId {
            inFlightRoutineReads = inFlightRoutineReads.filter { $0.key.scope.serverId != serverId }
            inFlightLinkedThreadReads = inFlightLinkedThreadReads.filter { $0.key.context.scope.serverId != serverId }
            inFlightAutoSettles = inFlightAutoSettles.filter { $0.context.scope.serverId != serverId }
            activeThreadSessions = activeThreadSessions.filter { $0.key.context.scope.serverId != serverId }
            if scopeSyncState?.scope.serverId == serverId {
                scopeSyncState = nil
                lastSyncError = nil
                isSyncingRoutines = false
            }
        } else {
            inFlightRoutineReads.removeAll()
            inFlightLinkedThreadReads.removeAll()
            inFlightAutoSettles.removeAll()
            activeThreadSessions.removeAll()
            scopeSyncState = nil
            lastSyncError = nil
            isSyncingRoutines = false
        }
    }

    /// Atomically commits verified routine history observations, outcomes, cursor,
    /// history gap state, and optional thread hint in a single serialized write.
    @discardableResult
    public func commitHistoryResult(
        _ result: T3RoutineHistoryResult,
        mailboxContext: RoutineTaskMailboxContext = .singleMailboxRoutine,
        threadHint: RoutineTaskThreadHint? = nil,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskHistoryCommitOutcome {
        let resolvedContext = try context ?? requireActiveContext()
        guard result.projectId == resolvedContext.scope.projectId,
              result.observations.allSatisfy({
                  $0.projectId == result.projectId && $0.routineId == result.routineId &&
                      $0.boundThreadId == result.boundThreadId
              }) else {
            throw RoutineTaskStoreError.scopeMismatch
        }

        let observedAt = now()
        return try await commitScopedMutation(context: resolvedContext) { state in
            let original = state
            let bindingKey = RoutineTaskBindingKey(routineId: result.routineId, boundThreadId: result.boundThreadId)
            let activeBinding = state.reducer.routineStates[result.routineId]?.activeBoundThreadId
            guard activeBinding == nil || activeBinding == result.boundThreadId,
                  result.nextCursor == (result.observations.last?.cursor ?? state.cursors[bindingKey]) else {
                throw RoutineTaskStoreError.staleContext
            }
            var appliedOutcomes: [RoutineTaskReductionOutcome] = []

            for observation in result.observations {
                let outcome = RoutineTaskReducer.apply(
                    .observeRun(
                        observation,
                        mailboxContext: mailboxContext,
                        observedAt: observedAt,
                        expectedScope: resolvedContext.scope,
                        expectedEpoch: state.reducer.epoch
                    ),
                    to: &state.reducer
                )
                appliedOutcomes.append(outcome)
                if case .applied = outcome {
                    state.cursors[bindingKey] = observation.cursor
                    state.outcomes[bindingKey] = RoutineTaskBindingOutcome(
                        observation: observation,
                        recordedAt: observedAt
                    )
                }
            }

            // An older read can complete after a newer import. Never rewind its
            // cursor or install stale coverage, gap or hint metadata.
            guard state.cursors[bindingKey] == result.nextCursor else {
                throw RoutineTaskStoreError.staleContext
            }
            if let gap = result.historyGap, state.historyGaps[bindingKey] == nil {
                state.historyGaps[bindingKey] = RoutineTaskPersistedHistoryGap(
                    missingCursor: gap.missingCursor,
                    earliestAvailableRunId: gap.earliestAvailableRunId,
                    earliestAvailableOrdinal: gap.earliestAvailableOrdinal,
                    detectedAt: observedAt
                )
            }
            // One detail read only inspects the matching schedule, even if other
            // routines share its thread. Invalidate stale hints across restarts.
            if !result.isComplete {
                state.bindingHints?[bindingKey] = nil
            } else if let threadHint,
                      threadHint.inspectedAt >= (state.bindingHints?[bindingKey]?.inspectedAt ?? .distantPast) {
                if state.bindingHints == nil { state.bindingHints = [:] }
                state.bindingHints?[bindingKey] = threadHint
            }

            let summary = RoutineTaskHistoryCommitOutcome(
                appliedOutcomes: appliedOutcomes,
                cursor: state.cursors[bindingKey],
                hasHistoryGap: state.historyGaps[bindingKey] != nil,
                isComplete: result.isComplete
            )
            return (commit: state != original, result: summary)
        }
    }

    // MARK: - Local Triage Decisions (Zero MCP Writes)

    @discardableResult
    public func settle(
        identity: RoutineTaskIdentity,
        displayedVersion: Int,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope else { throw RoutineTaskStoreError.scopeMismatch }
        return try await applyReducerAction(
            .settle(identity: identity, displayedVersion: displayedVersion, at: now()),
            context: resolved
        )
    }

    @discardableResult
    public func reopen(
        identity: RoutineTaskIdentity,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope else { throw RoutineTaskStoreError.scopeMismatch }
        return try await applyReducerAction(.reopen(identity: identity, at: now()), context: resolved)
    }

    @discardableResult
    public func archive(
        identity: RoutineTaskIdentity,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope else { throw RoutineTaskStoreError.scopeMismatch }
        return try await commitScopedMutation(context: resolved) { state in
            // Archived rows are hidden, so keep unresolved delivery recovery reachable.
            guard state.pendingLaunches[identity] == nil else {
                throw T3MCPError.toolError(L10n.string(
                    "Check delivery before archiving this task.", language: self.connection.settings.language
                ))
            }
            let outcome = RoutineTaskReducer.apply(.archive(identity: identity, at: self.now()), to: &state.reducer)
            guard case .applied = outcome else {
                return (commit: false, result: outcome)
            }
            state.reducer.tasksByID[identity]?.compactArchivedDisplayData()
            return (commit: true, result: outcome)
        }
    }

    // MARK: - Ephemeral Draft Indicators (In-Memory Only, Never Persisted)

    @discardableResult
    public func stageDraft(identity: RoutineTaskIdentity, version: Int) -> RoutineTaskReductionOutcome {
        guard let scope = activeScope, identity.scope == scope,
              var state = scopedStates[scope] else {
            return .ignored(.scopeMismatch)
        }
        let outcome = RoutineTaskReducer.apply(.stageDraft(identity: identity, version: version), to: &state.reducer)
        if case .applied = outcome {
            scopedStates[scope] = state
        }
        return outcome
    }

    @discardableResult
    public func clearDraft(identity: RoutineTaskIdentity) -> RoutineTaskReductionOutcome {
        guard let scope = activeScope, identity.scope == scope,
              var state = scopedStates[scope] else {
            return .ignored(.scopeMismatch)
        }
        let outcome = RoutineTaskReducer.apply(.clearDraft(identity: identity), to: &state.reducer)
        if case .applied = outcome {
            scopedStates[scope] = state
        }
        return outcome
    }

    // MARK: - Scoped Links & Pending Launch Receipts

    @discardableResult
    public func recordPendingLaunch(
        identity: RoutineTaskIdentity,
        submittedVersion: Int,
        clientRequestId: String,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskPendingLaunchReceipt {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope else { throw RoutineTaskStoreError.scopeMismatch }
        let trimmedRequestId = clientRequestId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRequestId.isEmpty else { throw RoutineTaskStoreError.invalidRequestID }

        let receipt = RoutineTaskPendingLaunchReceipt(
            clientRequestId: trimmedRequestId,
            taskIdentity: identity,
            submittedVersion: submittedVersion,
            createdAt: now()
        )
        return try await commitScopedMutation(context: resolved) { state in
            guard let task = state.reducer.tasksByID[identity] else {
                throw RoutineTaskStoreError.taskNotFound
            }
            guard task.linkedThreadId == nil, state.pendingLaunches[identity] == nil else {
                throw RoutineTaskStoreError.launchAlreadyLinkedOrPending
            }
            guard submittedVersion == task.version, task.triageState == .open else {
                throw RoutineTaskStoreError.staleContext
            }
            guard !state.pendingLaunches.values.contains(where: { $0.clientRequestId == trimmedRequestId }) else {
                throw RoutineTaskStoreError.invalidRequestID
            }
            state.pendingLaunches[identity] = receipt
            return (commit: true, result: receipt)
        }
    }

    @discardableResult
    public func confirmThreadLaunch(
        identity: RoutineTaskIdentity,
        threadId: String,
        submittedVersion: Int,
        assumedInitiallyUnsettled: Bool = false,
        clientRequestId: String,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope else { throw RoutineTaskStoreError.scopeMismatch }
        return try await commitScopedMutation(context: resolved) { state in
            guard let receipt = state.pendingLaunches[identity],
                  receipt.clientRequestId == clientRequestId, receipt.submittedVersion == submittedVersion else {
                throw RoutineTaskStoreError.staleContext
            }
            let outcome = RoutineTaskReducer.apply(
                .confirmThreadLaunch(
                    identity: identity,
                    threadId: threadId,
                    submittedVersion: submittedVersion,
                    assumedInitiallyUnsettled: assumedInitiallyUnsettled,
                    at: self.now()
                ),
                to: &state.reducer
            )
            switch outcome {
            case .applied, .ignored(.noChange):
                state.pendingLaunches[identity] = nil
                return (commit: true, result: outcome)
            case .ignored:
                return (commit: false, result: outcome)
            }
        }
    }

    public func abandonPendingLaunch(
        identity: RoutineTaskIdentity,
        clientRequestId: String,
        context: RoutineTaskCommitContext? = nil
    ) async throws {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope else { throw RoutineTaskStoreError.scopeMismatch }
        _ = try await commitScopedMutation(context: resolved) { state in
            guard let existing = state.pendingLaunches[identity],
                  existing.clientRequestId == clientRequestId else {
                return (commit: false, result: ())
            }
            state.pendingLaunches[identity] = nil
            return (commit: true, result: ())
        }
    }

    @discardableResult
    public func confirmThreadSettle(
        identity: RoutineTaskIdentity,
        projectId: String,
        threadId: String,
        settledAt: String? = nil,
        expectedHandledVersion: Int? = nil,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope, projectId == resolved.scope.projectId else {
            throw RoutineTaskStoreError.scopeMismatch
        }
        return try await applyReducerAction(
            .confirmThreadSettle(
                identity: identity,
                projectId: projectId,
                threadId: threadId,
                settledAt: settledAt,
                expectedHandledVersion: expectedHandledVersion,
                at: now()
            ),
            context: resolved
        )
    }

    @discardableResult
    public func observeLinkedThreadStatus(
        identity: RoutineTaskIdentity,
        update: RoutineTaskLinkedThreadUpdate,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        guard identity.scope == resolved.scope else { throw RoutineTaskStoreError.scopeMismatch }
        return try await applyReducerAction(
            .observeLinkedThreadStatus(identity: identity, update: update, at: now()),
            context: resolved
        )
    }

    @discardableResult
    public func observeLinkedThreadStatusForThread(
        projectId: String,
        threadId: String,
        update: RoutineTaskLinkedThreadUpdate,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        guard projectId == resolved.scope.projectId else { throw RoutineTaskStoreError.scopeMismatch }
        return try await applyReducerAction(
            .observeLinkedThreadStatusForThread(projectId: projectId, threadId: threadId, update: update, at: now()),
            context: resolved
        )
    }

    /// Persist the confirmed action and its status in one write across all linked tasks.
    /// A task that changed while the request was in flight retains its local decision.
    func applyConfirmedOrganization(
        _ snapshot: RoutineTaskLinkedThreadSnapshot,
        action: T3ThreadOrganizeAction,
        handledVersions: [RoutineTaskIdentity: Int],
        context: RoutineTaskCommitContext
    ) async throws {
        guard snapshot.projectId == context.scope.projectId else { throw RoutineTaskStoreError.scopeMismatch }
        let key = InFlightLinkedThreadKey(context: context, threadId: snapshot.threadId)
        inFlightLinkedThreadReads[key]?.cancel()
        let at = now()
        try await commitScopedMutation(context: context) { state in
            let original = state.reducer
            for task in original.tasksByID.values where task.linkedThreadId == snapshot.threadId && task.triageState != .archived {
                if action == .settle && task.section == .inThread {
                    guard let version = handledVersions[task.identity], task.handledVersion == version else { continue }
                    RoutineTaskReducer.apply(.confirmThreadSettle(
                        identity: task.identity, projectId: snapshot.projectId, threadId: snapshot.threadId,
                        settledAt: snapshot.settledAt, expectedHandledVersion: version, at: at
                    ), to: &state.reducer)
                }
                RoutineTaskReducer.apply(.observeLinkedThreadStatus(
                    identity: task.identity, update: .verified(snapshot), at: at
                ), to: &state.reducer)
            }
            return (commit: state.reducer != original, result: ())
        }
    }

    /// Localized status label for a task's linked thread (including `"Status unavailable"`).
    public func linkedThreadStatusLabel(for identity: RoutineTaskIdentity) -> String? {
        guard let task = task(for: identity), let status = task.linkedThreadDisplayStatus else {
            return nil
        }
        let language = connection.settings.language
        switch status {
        case .working:
            return L10n.string("Working", language: language)
        case .needsInput:
            return L10n.string("Needs input", language: language)
        case .failed:
            return L10n.string("Failed", language: language)
        case .ready:
            return L10n.string("Ready", language: language)
        case .settled:
            return L10n.string("Settled", language: language)
        case .archived:
            return L10n.string("Archived", language: language)
        case .statusUnavailable:
            return L10n.string("Status unavailable", language: language)
        }
    }

    public func isRefreshingLinkedThread(for identity: RoutineTaskIdentity) -> Bool {
        guard let context = captureContext(), let threadId = task(for: identity)?.linkedThreadId else { return false }
        return inFlightLinkedThreadReads[InFlightLinkedThreadKey(context: context, threadId: threadId)] != nil
    }

    /// Reconciles linked-thread status for non-archived tasks in the active verified workspace.
    /// Uses recent summaries first when they match the verified project and carry explicit status,
    /// and resolves absent or status-missing threads on demand by ID via `t3_thread_read`.
    public func syncLinkedThreadStatuses(
        threadSummaries: [T3ThreadSummary],
        forceReadAbsent: Bool = false,
        context: RoutineTaskCommitContext? = nil
    ) async {
        guard let resolvedContext = context ?? captureContext(),
              isCurrent(resolvedContext),
              let reducer = activeReducerState else {
            return
        }

        let linkedTasks = reducer.tasksByID.values.filter {
            $0.triageState != .archived && $0.linkedThreadId != nil
        }
        guard !linkedTasks.isEmpty else { return }

        let projectId = resolvedContext.scope.projectId
        var verifiedSummaries: [String: T3ThreadSummary] = [:]
        for summary in threadSummaries where summary.projectId == projectId {
            verifiedSummaries[summary.id] = summary
        }

        let grouped = Dictionary(grouping: linkedTasks) { $0.linkedThreadId! }
        for threadId in grouped.keys.sorted() {
            guard isCurrent(resolvedContext), !Task.isCancelled else { return }
            let tasksForThread = grouped[threadId] ?? []

            if let summary = verifiedSummaries[threadId],
               let snapshot = summary.linkedThreadSnapshot(verifyingProjectId: projectId) {
                do {
                    _ = try await observeLinkedThreadStatusForThread(
                        projectId: projectId,
                        threadId: threadId,
                        update: .verified(snapshot),
                        context: resolvedContext
                    )
                } catch RoutineTaskStoreError.staleContext, RoutineTaskStoreError.scopeMismatch, RoutineTaskStoreError.noActiveScope, is CancellationError {
                    return
                } catch {
                    continue
                }
                continue
            }

            let hasActiveHandling = tasksForThread.contains { $0.section == .inThread }
            let needsInitialSnapshot = tasksForThread.contains { $0.linkedThreadSnapshot == nil }
            guard hasActiveHandling || forceReadAbsent || needsInitialSnapshot else {
                continue
            }
            _ = await resolveLinkedThreadByID(threadId, context: resolvedContext)
        }
    }

    /// Explicit user-triggered retry for a task whose linked conversation status is unavailable or stale.
    /// Always reads the linked conversation by ID with project verification and caches the confirmed state.
    @discardableResult
    public func retryLinkedThreadStatus(
        for identity: RoutineTaskIdentity,
        context: RoutineTaskCommitContext? = nil
    ) async -> RoutineTaskLinkedThreadAvailability {
        guard let resolvedContext = context ?? captureContext(),
              isCurrent(resolvedContext),
              identity.scope == resolvedContext.scope,
              let currentTask = task(for: identity),
              currentTask.triageState != .archived,
              let threadId = currentTask.linkedThreadId else {
            return .unknown
        }
        return await resolveLinkedThreadByID(threadId, context: resolvedContext)
    }

    private func resolveLinkedThreadByID(
        _ threadId: String,
        context: RoutineTaskCommitContext
    ) async -> RoutineTaskLinkedThreadAvailability {
        guard isCurrent(context),
              let instance = connection.activeInstance,
              instance.id == context.scope.serverId,
              connection.isInstanceAuthorized(instance) else {
            return .unknown
        }

        let key = InFlightLinkedThreadKey(context: context, threadId: threadId)
        if let existing = inFlightLinkedThreadReads[key] {
            return await existing.value
        }

        let readTask = Task<RoutineTaskLinkedThreadAvailability, Never> { @MainActor [self] in
            defer { inFlightLinkedThreadReads[key] = nil }
            guard isCurrent(context), !Task.isCancelled else { return .unknown }
            let projectId = context.scope.projectId
            let client = connection.mcpClient(for: instance)
            do {
                let detail = try await client.readPage(
                    threadId: threadId,
                    limit: 1,
                    runLimit: 1,
                    verifyingProjectId: projectId
                )
                guard isCurrent(context), !Task.isCancelled else { return .unknown }
                guard detail.threadId == threadId,
                      let snapshot = detail.linkedThreadSnapshot(verifyingProjectId: projectId) else {
                    _ = try? await observeLinkedThreadStatusForThread(
                        projectId: projectId,
                        threadId: threadId,
                        update: .unavailable,
                        context: context
                    )
                    return .unavailable
                }
                do {
                    try await observeLinkedThreadStatusForThread(
                        projectId: projectId, threadId: threadId, update: .verified(snapshot), context: context
                    )
                } catch {
                    return isCurrent(context) ? .unavailable : .unknown
                }
                guard isCurrent(context) else { return .unknown }
                let records = activeReducerState?.tasksByID.values.filter {
                    $0.linkedThreadId == threadId && $0.triageState != .archived
                } ?? []
                guard !records.isEmpty else { return .unknown }
                return records.allSatisfy { $0.linkedThreadAvailability == .available } ? .available : .unavailable
            } catch is CancellationError {
                return .unknown
            } catch {
                guard isCurrent(context), !Task.isCancelled else { return .unknown }
                if case T3OAuthError.sessionExpired = error {
                    connection.syncAuthState(for: instance.id)
                    return .unavailable
                }
                _ = try? await observeLinkedThreadStatusForThread(
                    projectId: projectId,
                    threadId: threadId,
                    update: .unavailable,
                    context: context
                )
                return .unavailable
            }
        }
        inFlightLinkedThreadReads[key] = readTask
        return await readTask.value
    }

    @discardableResult
    public func updateRoutineStatus(
        routineId: String,
        status: RoutineTaskRoutineStatus,
        detail: String? = nil,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        return try await applyReducerAction(
            .updateRoutineStatus(routineId: routineId, status: status, detail: detail, at: now()),
            context: resolved
        )
    }

    @discardableResult
    public func rebindRoutine(
        routineId: String,
        newBoundThreadId: String,
        context: RoutineTaskCommitContext? = nil
    ) async throws -> RoutineTaskReductionOutcome {
        let resolved = try context ?? requireActiveContext()
        return try await applyReducerAction(
            .rebindRoutine(routineId: routineId, newBoundThreadId: newBoundThreadId, at: now()),
            context: resolved
        )
    }

    /// Compacts archived display data across all stored scopes without ever evicting
    /// archived mute keys or settled task decisions by age or count.
    public func compact() async throws {
        let expectedWriteGen = writeGeneration
        try await enqueueSerialized { [self] in
            guard !connection.resetIncomplete, writeGeneration == expectedWriteGen else {
                throw RoutineTaskStoreError.staleContext
            }
            try ensureLoaded()
            // Encoding already compacts archived records.
            let data = try encodeDocument(from: scopedStates)
            inFlightWriteCount += 1
            defer { inFlightWriteCount -= 1 }
            try await persistence.save(data)
            guard !connection.resetIncomplete, writeGeneration == expectedWriteGen else {
                throw RoutineTaskStoreError.staleContext
            }
            // Never restore scopes cleared or drafts edited while save was suspended.
            for (scope, state) in scopedStates {
                for (id, task) in state.reducer.tasksByID where task.triageState == .archived {
                    scopedStates[scope]?.reducer.tasksByID[id]?.compactArchivedDisplayData()
                }
            }
            persistenceError = nil
        }
    }

    // MARK: - Lifecycle, Account Clearing & Reset

    func resetForActivation() {
        clearTransientSyncState()
        if needsReload && !connection.resetIncomplete { loadPersistedState() }
    }

    /// Purges all stored tasks, decisions, drafts, cursors, outcomes, hints, and pending
    /// launches for `serverId`, invalidating any in-flight write for that server.
    func clearState(for serverId: UUID) {
        clearTransientSyncState(for: serverId)
        serverGenerations[serverId, default: 0] &+= 1
        let hadData = scopedStates.keys.contains { $0.serverId == serverId }
        scopedStates = scopedStates.filter { $0.key.serverId != serverId }
        guard hadData || inFlightWriteCount > 0 else { return }
        schedulePersistAuthoritativeState(expectedWriteGeneration: writeGeneration)
    }

    /// Invalidates queued writes and clears all in-memory state immediately.
    @discardableResult
    func beginReset() -> UInt64 {
        clearTransientSyncState()
        writeGeneration &+= 1
        serverGenerations.removeAll()
        scopedStates.removeAll()
        needsReload = false
        persistenceError = nil
        return writeGeneration
    }

    func deletePersistedFile() -> Bool {
        do {
            try persistence.delete()
            return true
        } catch {
            let ns = error as NSError
            Log.storage.error("Failed to delete routine tasks store domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            persistenceError = error.localizedDescription
            return false
        }
    }

    func drainWritesAndDeleteForReset(expectedResetGeneration: UInt64) async -> Bool {
        while let tail = writeQueueTail {
            let token = writeQueueToken
            await tail.value
            guard writeGeneration == expectedResetGeneration else { return false }
            if token == writeQueueToken {
                writeQueueTail = nil
                break
            }
        }
        guard writeGeneration == expectedResetGeneration else { return false }
        return deletePersistedFile()
    }

    public func waitForPendingWrites() async {
        while let tail = writeQueueTail {
            let token = writeQueueToken
            await tail.value
            if token == writeQueueToken {
                writeQueueTail = nil
                break
            }
        }
    }

    // MARK: - Internal Helpers

    private func requireActiveContext() throws -> RoutineTaskCommitContext {
        guard let context = captureContext() else {
            throw RoutineTaskStoreError.noActiveScope
        }
        return context
    }

    private func isCurrent(_ context: RoutineTaskCommitContext) -> Bool {
        !connection.resetIncomplete
            && activeScope == context.scope
            && connection.workspaceEpoch == context.workspaceEpoch
    }

    private func applyReducerAction(
        _ action: RoutineTaskReducerAction,
        context: RoutineTaskCommitContext
    ) async throws -> RoutineTaskReductionOutcome {
        try await commitScopedMutation(context: context) { state in
            let original = state.reducer
            let outcome = RoutineTaskReducer.apply(action, to: &state.reducer)
            return (commit: state.reducer != original, result: outcome)
        }
    }

    private func commitScopedMutation<Result: Sendable>(
        context: RoutineTaskCommitContext,
        mutate: @escaping @MainActor (inout RoutineTaskScopedState) throws -> (commit: Bool, result: Result)
    ) async throws -> Result {
        let expectedWriteGen = writeGeneration
        let expectedServerGen = serverGenerations[context.scope.serverId, default: 0]

        return try await enqueueSerialized { [self] in
            guard !connection.resetIncomplete,
                  writeGeneration == expectedWriteGen,
                  serverGenerations[context.scope.serverId, default: 0] == expectedServerGen,
                  isCurrent(context) else {
                throw RoutineTaskStoreError.staleContext
            }

            try ensureLoaded()
            let original = scopedStates[context.scope] ?? RoutineTaskScopedState(scope: context.scope)
            var candidateScopeState = original
            let (shouldCommit, result) = try mutate(&candidateScopeState)
            guard shouldCommit else {
                return result
            }

            var candidateAllScopes = scopedStates
            candidateAllScopes[context.scope] = candidateScopeState
            let data = try encodeDocument(from: candidateAllScopes)

            inFlightWriteCount += 1
            defer { inFlightWriteCount -= 1 }
            do {
                try await persistence.save(data)
            } catch {
                if writeGeneration == expectedWriteGen,
                   serverGenerations[context.scope.serverId, default: 0] == expectedServerGen {
                    persistenceError = error.localizedDescription
                }
                let ns = error as NSError
                Log.storage.error("Failed to save routine tasks store domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                throw error
            }

            guard !connection.resetIncomplete,
                  writeGeneration == expectedWriteGen,
                  serverGenerations[context.scope.serverId, default: 0] == expectedServerGen else {
                throw RoutineTaskStoreError.staleContext
            }
            guard isCurrent(context) else {
                schedulePersistAuthoritativeState(expectedWriteGeneration: expectedWriteGen)
                throw RoutineTaskStoreError.staleContext
            }

            // Drafts can change synchronously while a durable transaction awaits I/O.
            if let live = scopedStates[context.scope] {
                for (id, record) in live.reducer.tasksByID
                    where record.draftVersion != original.reducer.tasksByID[id]?.draftVersion {
                    candidateScopeState.reducer.tasksByID[id]?.draftVersion = record.draftVersion
                }
            }
            scopedStates[context.scope] = candidateScopeState
            persistenceError = nil
            return result
        }
    }

    private func schedulePersistAuthoritativeState(expectedWriteGeneration: UInt64) {
        let previous = writeQueueTail
        let task = Task<Void, Never> { @MainActor [weak self] in
            await previous?.value
            guard let self, !self.connection.resetIncomplete,
                  self.writeGeneration == expectedWriteGeneration else { return }
            do {
                try self.ensureLoaded()
                let data = try self.encodeDocument(from: self.scopedStates)
                self.inFlightWriteCount += 1
                defer { self.inFlightWriteCount -= 1 }
                try await self.persistence.save(data)
                if self.writeGeneration == expectedWriteGeneration {
                    self.persistenceError = nil
                }
            } catch {
                if self.writeGeneration == expectedWriteGeneration {
                    self.persistenceError = error.localizedDescription
                }
                let ns = error as NSError
                Log.storage.error("Failed to reconcile routine tasks store domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
        }
        writeQueueToken &+= 1
        writeQueueTail = task
    }

    private func enqueueSerialized<T: Sendable>(
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let previous = writeQueueTail
        let task = Task<T, Error> { @MainActor in
            await previous?.value
            return try await operation()
        }
        let tail = Task<Void, Never> { @MainActor in
            _ = try? await task.value
        }
        writeQueueToken &+= 1
        writeQueueTail = tail
        return try await task.value
    }

    // A protected, damaged or newer document is never an empty store. Retry
    // loading before any mutation so unrelated scopes and decisions survive.
    private func ensureLoaded() throws {
        if needsReload { loadPersistedState() }
        guard !needsReload else { throw RoutineTaskStoreError.unreadableStorage }
    }

    private func loadPersistedState() {
        do {
            guard let data = try persistence.load() else {
                needsReload = false
                persistenceError = nil
                return
            }
            let document = try JSONDecoder().decode(RoutineTaskPersistenceDocument.self, from: data)
            guard document.version == RoutineTaskPersistenceDocument.currentVersion else {
                throw RoutineTaskStoreError.unreadableStorage
            }
            var loaded: [RoutineTaskScope: RoutineTaskScopedState] = [:]
            for state in document.scopes {
                let scope = state.scope
                // An account purge can be interrupted between ID rotation and the disk write.
                guard connection.instances.contains(where: { $0.id == scope.serverId }),
                      connection.accountId(for: scope.serverId) == scope.accountId else { continue }
                guard loaded[scope] == nil,
                      state.reducer.tasksByID.allSatisfy({ $0.key.scope == scope && $0.key == $0.value.identity }),
                      state.reducer.suggestionsByID.allSatisfy({ $0.key.scope == scope && $0.key == $0.value.suggestionID }),
                      state.pendingLaunches.allSatisfy({ $0.key.scope == scope && $0.key == $0.value.taskIdentity }) else {
                    throw RoutineTaskStoreError.unreadableStorage
                }
                loaded[scope] = state.sanitizedForPersistence()
            }
            scopedStates = loaded
            persistenceError = nil
            needsReload = false
            if loaded.count != document.scopes.count {
                schedulePersistAuthoritativeState(expectedWriteGeneration: writeGeneration)
            }
        } catch {
            needsReload = true
            let ns = error as NSError
            Log.storage.error("Failed to load routine tasks store domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            persistenceError = error.localizedDescription
        }
    }

    private func encodeDocument(from states: [RoutineTaskScope: RoutineTaskScopedState]) throws -> Data {
        let sorted = states.values
            .sorted { $0.scope.canonicalID < $1.scope.canonicalID }
            .map { $0.sanitizedForPersistence() }
        let document = RoutineTaskPersistenceDocument(
            version: RoutineTaskPersistenceDocument.currentVersion,
            scopes: sorted
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }
}
