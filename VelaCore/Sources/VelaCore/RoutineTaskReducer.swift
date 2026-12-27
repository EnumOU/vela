import Foundation

// MARK: - Triage, Section & Mailbox Models

/// Device-local triage state, modeled independently of `linkedThreadId`.
public enum RoutineTaskTriageState: String, Codable, Hashable, CaseIterable, Sendable {
    case open
    case settled
    case archived
}

/// UI section membership derived from triage state, thread link, and handled version.
public enum RoutineTaskSection: String, Codable, Hashable, CaseIterable, Sendable {
    case open
    case inThread = "in_thread"
    case settled
    case archived
}

/// Connector-supplied mailbox verification context for a routine run.
/// Raw report output can never supply `.verified` — only a trusted connector may do so.
public enum RoutineTaskMailboxContext: Equatable, Hashable, Codable, Sendable {
    /// Single-mailbox routine without a connector-verified mailbox ID: match within this routine only.
    case singleMailboxRoutine
    /// Connector-verified stable mailbox identity: enables cross-routine merging.
    case verified(String)
    /// Mailbox could not be established unambiguously: demote findings to run-local suggestions.
    case ambiguous
}

/// Availability and health status of a reporting routine for provenance display.
public enum RoutineTaskRoutineStatus: String, Codable, Hashable, CaseIterable, Sendable {
    case active
    case partialCoverage = "partial_coverage"
    case unavailable
    case failed
    case malformedReport = "malformed_report"
    case paused
    case deleted
    case accessLost = "access_lost"
    case rebound

    public var isStaleOrUnavailable: Bool {
        switch self {
        case .active, .partialCoverage: return false
        case .unavailable, .failed, .malformedReport, .paused, .deleted, .accessLost, .rebound: return true
        }
    }
}

// MARK: - Due Date Helpers

public extension RoutineTaskCalendarDate {
    /// Exclusive end of this calendar day (00:00 of the following day) in `calendar`.
    func exclusiveEndOfDay(in calendar: Calendar) -> Date? {
        // The wire date is Gregorian even if the user's display calendar is not.
        var local = Calendar(identifier: .gregorian)
        local.timeZone = calendar.timeZone
        guard let start = local.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        return local.dateInterval(of: .day, for: start)?.end
    }
}

public extension RoutineTaskDueDate {
    /// Compares timestamps as instants and date-only deadlines as due through the end of that day locally.
    func isOverdue(at now: Date, calendar: Calendar = .current) -> Bool {
        switch self {
        case .timestamp(let instant):
            return now > instant
        case .dateOnly(let calendarDate):
            guard let endOfDay = calendarDate.exclusiveEndOfDay(in: calendar) else { return false }
            return now >= endOfDay
        }
    }

    /// Sort instant placing date-only deadlines at the end of their local calendar day.
    func effectiveSortInstant(in calendar: Calendar = .current) -> Date? {
        switch self {
        case .timestamp(let instant):
            return instant
        case .dateOnly(let calendarDate):
            return calendarDate.exclusiveEndOfDay(in: calendar)?.addingTimeInterval(-0.001)
        }
    }
}

// MARK: - Provenance, Conflict & Linked Thread Models

public struct RoutineTaskBindingKey: Hashable, Codable, Sendable {
    public let routineId: String
    public let boundThreadId: String

    public init(routineId: String, boundThreadId: String) {
        self.routineId = routineId
        self.boundThreadId = boundThreadId
    }
}

public struct RoutineTaskRunInterval: Equatable, Hashable, Codable, Sendable {
    public let startedAt: Date
    public let completedAt: Date

    public init?(startedAt: Date, completedAt: Date) {
        guard startedAt <= completedAt else { return nil }
        self.startedAt = startedAt
        self.completedAt = completedAt
    }

    public static func parse(startedAt: String?, completedAt: String?) -> RoutineTaskRunInterval? {
        guard let startedAt, let completedAt,
              case .timestamp(let start) = RoutineTaskDueDate.parse(startedAt),
              case .timestamp(let end) = RoutineTaskDueDate.parse(completedAt) else { return nil }
        return RoutineTaskRunInterval(startedAt: start, completedAt: end)
    }

    public func isStrictlyAfter(_ other: RoutineTaskRunInterval) -> Bool { startedAt > other.completedAt }
    public func isStrictlyBefore(_ other: RoutineTaskRunInterval) -> Bool { completedAt < other.startedAt }
}

public struct RoutineTaskBindingWatermark: Equatable, Hashable, Codable, Sendable {
    public let latestRunId: String
    public let latestOrdinal: Int?
    public let latestPromptPosition: Int
    public let latestRunInterval: RoutineTaskRunInterval?
    public let latestObservedAt: Date
    public let processedRunIds: Set<String>

    public init(
        latestRunId: String, latestOrdinal: Int?, latestPromptPosition: Int,
        latestRunInterval: RoutineTaskRunInterval? = nil, latestObservedAt: Date, processedRunIds: Set<String>
    ) {
        self.latestRunId = latestRunId
        self.latestOrdinal = latestOrdinal
        self.latestPromptPosition = latestPromptPosition
        self.latestRunInterval = latestRunInterval
        self.latestObservedAt = latestObservedAt
        self.processedRunIds = processedRunIds
    }
}

public struct RoutineTaskSourceSnapshot: Equatable, Hashable, Codable, Sendable {
    public var revision: String?
    public var dueAt: RoutineTaskDueDate?
    public var title: String
    public var summary: String?
    public var sourceURL: URL?
    public var action: RoutineTaskAction

    public init(
        revision: String? = nil, dueAt: RoutineTaskDueDate? = nil, title: String,
        summary: String? = nil, sourceURL: URL? = nil, action: RoutineTaskAction = .review
    ) {
        self.revision = revision
        self.dueAt = dueAt
        self.title = title
        self.summary = summary
        self.sourceURL = sourceURL
        self.action = action
    }
}

public struct RoutineTaskRoutineProvenance: Equatable, Hashable, Codable, Sendable {
    public let routineId: String
    public let boundThreadId: String
    public let latestRunId: String
    public let latestOrdinal: Int?
    public let latestPromptPosition: Int
    public let runInterval: RoutineTaskRunInterval?
    public let lastSeenAt: Date
    public let lastReportedRevision: String?
    public let lastReportedDueAt: RoutineTaskDueDate?

    public init(
        routineId: String, boundThreadId: String, latestRunId: String, latestOrdinal: Int? = nil,
        latestPromptPosition: Int, runInterval: RoutineTaskRunInterval? = nil, lastSeenAt: Date,
        lastReportedRevision: String? = nil, lastReportedDueAt: RoutineTaskDueDate? = nil
    ) {
        self.routineId = routineId
        self.boundThreadId = boundThreadId
        self.latestRunId = latestRunId
        self.latestOrdinal = latestOrdinal
        self.latestPromptPosition = latestPromptPosition
        self.runInterval = runInterval
        self.lastSeenAt = lastSeenAt
        self.lastReportedRevision = lastReportedRevision
        self.lastReportedDueAt = lastReportedDueAt
    }
}

public struct RoutineTaskSourceConflict: Equatable, Hashable, Codable, Sendable {
    public enum Reason: String, Codable, Hashable, Sendable {
        case crossRoutineUnordered = "cross_routine_unordered"
        case ambiguousDuplicateInRun = "ambiguous_duplicate_in_run"
    }

    public let reason: Reason
    public let reportingRoutineId: String
    public let reportingBoundThreadId: String
    public let reportingRunId: String
    public let reportingRunInterval: RoutineTaskRunInterval?
    public let conflictingRevision: String?
    public let conflictingDueAt: RoutineTaskDueDate?
    public let detectedAt: Date

    public init(
        reason: Reason, reportingRoutineId: String, reportingBoundThreadId: String, reportingRunId: String,
        reportingRunInterval: RoutineTaskRunInterval? = nil, conflictingRevision: String? = nil,
        conflictingDueAt: RoutineTaskDueDate? = nil, detectedAt: Date
    ) {
        self.reason = reason
        self.reportingRoutineId = reportingRoutineId
        self.reportingBoundThreadId = reportingBoundThreadId
        self.reportingRunId = reportingRunId
        self.reportingRunInterval = reportingRunInterval
        self.conflictingRevision = conflictingRevision
        self.conflictingDueAt = conflictingDueAt
        self.detectedAt = detectedAt
    }
}

public struct RoutineTaskLinkedThreadSnapshot: Equatable, Hashable, Codable, Sendable {
    public let projectId: String
    public let threadId: String
    public let settled: Bool
    public let settledAt: String?
    public let archived: Bool
    public let status: String?
    public let updatedAt: String?
    public let pendingRequestCount: Int?
    public let waitingForInput: Bool?

    public init(
        projectId: String, threadId: String, settled: Bool, settledAt: String? = nil,
        archived: Bool = false, status: String? = nil, updatedAt: String? = nil,
        pendingRequestCount: Int? = nil, waitingForInput: Bool? = nil
    ) {
        self.projectId = projectId
        self.threadId = threadId
        self.settled = settled
        self.settledAt = settledAt
        self.archived = archived
        self.status = status
        self.updatedAt = updatedAt
        self.pendingRequestCount = pendingRequestCount
        self.waitingForInput = waitingForInput
    }
}

public enum RoutineTaskLinkedThreadAvailability: String, Codable, Hashable, Sendable {
    case unknown
    case available
    case unavailable
}

public enum RoutineTaskLinkedThreadDisplayStatus: String, Equatable, Hashable, Sendable {
    case working
    case needsInput = "needs_input"
    case failed
    case ready
    case settled
    case archived
    case statusUnavailable = "status_unavailable"
}

public enum RoutineTaskLinkedThreadUpdate: Equatable, Hashable, Sendable {
    case verified(RoutineTaskLinkedThreadSnapshot)
    case unavailable
}

// MARK: - Task, Suggestion & Routine State Records

public struct RoutineTaskRecord: Equatable, Hashable, Codable, Identifiable, Sendable {
    public var id: String { identity.canonicalID }
    public let identity: RoutineTaskIdentity
    public var triageState: RoutineTaskTriageState
    public var version: Int
    public var acknowledgedVersion: Int?
    public var handledVersion: Int?
    public var draftVersion: Int?
    public var isUpdated: Bool
    public var source: RoutineTaskSourceSnapshot
    public var linkedThreadId: String?
    public var linkedThreadSnapshot: RoutineTaskLinkedThreadSnapshot?
    public var linkedThreadAvailability: RoutineTaskLinkedThreadAvailability
    /// True once active handling for `handledVersion` has observed or launched an unsettled thread,
    /// allowing a subsequent passive transition to `settled == true` to settle once.
    public var handlingSawUnsettledThread: Bool
    public var lastConfirmedSource: RoutineTaskRoutineProvenance
    public var routineProvenance: [String: RoutineTaskRoutineProvenance]
    public var sourceConflict: RoutineTaskSourceConflict?
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    public var lastMaterialChangeAt: Date?
    public var lastDecisionAt: Date?

    public init(
        identity: RoutineTaskIdentity, triageState: RoutineTaskTriageState = .open, version: Int = 1,
        acknowledgedVersion: Int? = nil, handledVersion: Int? = nil, draftVersion: Int? = nil,
        isUpdated: Bool = false, source: RoutineTaskSourceSnapshot, linkedThreadId: String? = nil,
        linkedThreadSnapshot: RoutineTaskLinkedThreadSnapshot? = nil,
        linkedThreadAvailability: RoutineTaskLinkedThreadAvailability = .unknown,
        handlingSawUnsettledThread: Bool = false, lastConfirmedSource: RoutineTaskRoutineProvenance,
        routineProvenance: [String: RoutineTaskRoutineProvenance], sourceConflict: RoutineTaskSourceConflict? = nil,
        firstSeenAt: Date, lastSeenAt: Date, lastMaterialChangeAt: Date? = nil, lastDecisionAt: Date? = nil
    ) {
        self.identity = identity
        self.triageState = triageState
        self.version = version
        self.acknowledgedVersion = acknowledgedVersion
        self.handledVersion = handledVersion
        self.draftVersion = draftVersion
        self.isUpdated = isUpdated
        self.source = source
        self.linkedThreadId = linkedThreadId
        self.linkedThreadSnapshot = linkedThreadSnapshot
        self.linkedThreadAvailability = linkedThreadAvailability
        self.handlingSawUnsettledThread = handlingSawUnsettledThread
        self.lastConfirmedSource = lastConfirmedSource
        self.routineProvenance = routineProvenance
        self.sourceConflict = sourceConflict
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
        self.lastMaterialChangeAt = lastMaterialChangeAt
        self.lastDecisionAt = lastDecisionAt
    }

    /// Open tasks appear in **In Thread** only while linked and actively handling the current version.
    public var section: RoutineTaskSection {
        switch triageState {
        case .open:
            return (linkedThreadId != nil && handledVersion == version) ? .inThread : .open
        case .settled:
            return .settled
        case .archived:
            return .archived
        }
    }

    public var hasActiveHandling: Bool { section == .inThread }
    public var needsSourceCheck: Bool { sourceConflict != nil }
    public var hasDraft: Bool { draftVersion != nil }
    public var hasStaleDraft: Bool { draftVersion.map { $0 < version } ?? false }
    public var isLinkedThreadStatusUnavailable: Bool { linkedThreadId != nil && linkedThreadAvailability == .unavailable }

    public var linkedThreadDisplayStatus: RoutineTaskLinkedThreadDisplayStatus? {
        guard linkedThreadId != nil else { return nil }
        if linkedThreadAvailability == .unavailable {
            return .statusUnavailable
        }
        guard let snapshot = linkedThreadSnapshot else {
            return .statusUnavailable
        }
        if snapshot.archived {
            return .archived
        }
        if snapshot.settled {
            return .settled
        }
        if snapshot.waitingForInput == true || (snapshot.pendingRequestCount ?? 0) > 0 { return .needsInput }
        switch snapshot.status?.lowercased() {
        case "preparing", "queued", "starting", "running":
            return .working
        case "waiting":
            return .needsInput
        case "failed", "cancelled", "interrupted", "rolled_back":
            return .failed
        case "completed", "idle":
            return .ready
        default:
            return .statusUnavailable
        }
    }
    public var sourceRevision: String? { source.revision }
    public var dueAt: RoutineTaskDueDate? { source.dueAt }
    public var title: String { source.title }
    public var summary: String? { source.summary }
    public var sourceURL: URL? { source.sourceURL }
    public var action: RoutineTaskAction { source.action }

    /// Generates a safe, local, editable composer seed from the task's allowlisted action
    /// and validated source identifiers, or `nil` when no source reference can be validated.
    public func draftPrompt(language: VoiceLanguage = .englishUS) -> String? {
        identity.source.draftPrompt(
            action: action, threadId: identity.threadId, key: identity.obligationKey, language: language
        )
    }
}

public struct RoutineTaskSuggestionRecord: Equatable, Hashable, Codable, Identifiable, Sendable {
    public var id: String { suggestionID.canonicalID }
    public let suggestionID: RoutineTaskSuggestionID
    public let suggestion: RoutineTaskSuggestion
    public let observedAt: Date

    public init(suggestionID: RoutineTaskSuggestionID, suggestion: RoutineTaskSuggestion, observedAt: Date) {
        self.suggestionID = suggestionID
        self.suggestion = suggestion
        self.observedAt = observedAt
    }
}

public struct RoutineTaskRoutineState: Equatable, Hashable, Codable, Sendable {
    public let routineId: String
    public var activeBoundThreadId: String?
    public var retiredBoundThreadIds: Set<String>
    public var status: RoutineTaskRoutineStatus
    public var statusDetail: String?
    public var latestRunId: String?
    public var latestCoverage: RoutineTaskCoverage?
    public var latestIssues: [String]
    public var lastObservedAt: Date?
    public var lastStatusChangedAt: Date?

    public init(
        routineId: String, activeBoundThreadId: String? = nil, retiredBoundThreadIds: Set<String> = [],
        status: RoutineTaskRoutineStatus = .active, statusDetail: String? = nil, latestRunId: String? = nil,
        latestCoverage: RoutineTaskCoverage? = nil, latestIssues: [String] = [],
        lastObservedAt: Date? = nil, lastStatusChangedAt: Date? = nil
    ) {
        self.routineId = routineId
        self.activeBoundThreadId = activeBoundThreadId
        self.retiredBoundThreadIds = retiredBoundThreadIds
        self.status = status
        self.statusDetail = statusDetail
        self.latestRunId = latestRunId
        self.latestCoverage = latestCoverage
        self.latestIssues = latestIssues
        self.lastObservedAt = lastObservedAt
        self.lastStatusChangedAt = lastStatusChangedAt
    }

    public var isStaleOrUnavailable: Bool { status.isStaleOrUnavailable }
}

// MARK: - Reducer State

public struct RoutineTaskReducerState: Equatable, Codable, Sendable {
    public let scope: RoutineTaskScope
    public var epoch: UInt64
    public var tasksByID: [RoutineTaskIdentity: RoutineTaskRecord]
    public var suggestionsByID: [RoutineTaskSuggestionID: RoutineTaskSuggestionRecord]
    public var bindingWatermarks: [RoutineTaskBindingKey: RoutineTaskBindingWatermark]
    public var routineStates: [String: RoutineTaskRoutineState]

    public init(
        scope: RoutineTaskScope, epoch: UInt64 = 0,
        tasksByID: [RoutineTaskIdentity: RoutineTaskRecord] = [:],
        suggestionsByID: [RoutineTaskSuggestionID: RoutineTaskSuggestionRecord] = [:],
        bindingWatermarks: [RoutineTaskBindingKey: RoutineTaskBindingWatermark] = [:],
        routineStates: [String: RoutineTaskRoutineState] = [:]
    ) {
        self.scope = scope
        self.epoch = epoch
        self.tasksByID = tasksByID
        self.suggestionsByID = suggestionsByID
        self.bindingWatermarks = bindingWatermarks
        self.routineStates = routineStates
    }

    public func task(for identity: RoutineTaskIdentity) -> RoutineTaskRecord? { tasksByID[identity] }
    public func suggestion(for id: RoutineTaskSuggestionID) -> RoutineTaskSuggestionRecord? { suggestionsByID[id] }

    /// Badge counts items in the active workspace's **Open** section only.
    public var openBadgeCount: Int {
        tasksByID.values.reduce(into: 0) { if $1.section == .open { $0 += 1 } }
    }

    /// Returns tasks in `section` sorted per section rules (Open: overdue, earliest deadline, Updated, recent).
    public func tasks(
        in section: RoutineTaskSection, now: Date = Date(), calendar: Calendar = .current
    ) -> [RoutineTaskRecord] {
        let filtered = tasksByID.values.filter { $0.section == section }
        guard section == .open else {
            return filtered.sorted {
                $0.lastSeenAt != $1.lastSeenAt ? $0.lastSeenAt > $1.lastSeenAt : $0.identity.canonicalID < $1.identity.canonicalID
            }
        }
        return filtered.sorted { Self.compareOpenTasks($0, $1, now: now, calendar: calendar) }
    }

    /// Run-local suggestions for a routine, optionally narrowed to a single run ID.
    public func suggestions(forRoutineId routineId: String, runId: String? = nil) -> [RoutineTaskSuggestionRecord] {
        suggestionsByID.values
            .filter { $0.suggestionID.routineId == routineId && (runId == nil || $0.suggestionID.runId == runId) }
            .sorted {
                if $0.observedAt != $1.observedAt { return $0.observedAt > $1.observedAt }
                if $0.suggestionID.runId != $1.suggestionID.runId { return $0.suggestionID.runId < $1.suggestionID.runId }
                return $0.suggestionID.itemIndex < $1.suggestionID.itemIndex
            }
    }

    /// True when every reporting routine known for this task is currently stale or unavailable.
    public func hasStaleOrUnavailableProvenance(for identity: RoutineTaskIdentity) -> Bool {
        guard let task = tasksByID[identity], !task.routineProvenance.isEmpty else { return false }
        return task.routineProvenance.values.allSatisfy { source in
            guard let routine = routineStates[source.routineId] else { return true }
            return routine.isStaleOrUnavailable || routine.activeBoundThreadId != source.boundThreadId
        }
    }

    private static func compareOpenTasks(
        _ lhs: RoutineTaskRecord, _ rhs: RoutineTaskRecord, now: Date, calendar: Calendar
    ) -> Bool {
        let lhsOverdue = lhs.dueAt?.isOverdue(at: now, calendar: calendar) ?? false
        let rhsOverdue = rhs.dueAt?.isOverdue(at: now, calendar: calendar) ?? false
        if lhsOverdue != rhsOverdue { return lhsOverdue }

        switch (lhs.dueAt?.effectiveSortInstant(in: calendar), rhs.dueAt?.effectiveSortInstant(in: calendar)) {
        case (.some(let l), .some(let r)) where l != r: return l < r
        case (.some, .none): return true
        case (.none, .some): return false
        default: break
        }
        if lhs.isUpdated != rhs.isUpdated { return lhs.isUpdated }
        if lhs.lastSeenAt != rhs.lastSeenAt { return lhs.lastSeenAt > rhs.lastSeenAt }
        return lhs.identity.canonicalID < rhs.identity.canonicalID
    }
}

// MARK: - Reducer Actions & Outcomes

public enum RoutineTaskReducerAction: Equatable, Sendable {
    case observeRun(
        T3RoutineRunObservation,
        mailboxContext: RoutineTaskMailboxContext = .singleMailboxRoutine,
        observedAt: Date,
        expectedScope: RoutineTaskScope? = nil,
        expectedEpoch: UInt64? = nil
    )
    case settle(identity: RoutineTaskIdentity, displayedVersion: Int, at: Date)
    case reopen(identity: RoutineTaskIdentity, at: Date)
    case archive(identity: RoutineTaskIdentity, at: Date)
    case stageDraft(identity: RoutineTaskIdentity, version: Int)
    case clearDraft(identity: RoutineTaskIdentity)
    case confirmThreadLaunch(
        identity: RoutineTaskIdentity, threadId: String, submittedVersion: Int,
        assumedInitiallyUnsettled: Bool = false, at: Date
    )
    case confirmThreadSettle(
        identity: RoutineTaskIdentity, projectId: String, threadId: String,
        settledAt: String? = nil, expectedHandledVersion: Int? = nil, at: Date
    )
    case observeLinkedThreadStatus(identity: RoutineTaskIdentity, update: RoutineTaskLinkedThreadUpdate, at: Date)
    case observeLinkedThreadStatusForThread(projectId: String, threadId: String, update: RoutineTaskLinkedThreadUpdate, at: Date)
    case updateRoutineStatus(routineId: String, status: RoutineTaskRoutineStatus, detail: String? = nil, at: Date)
    case rebindRoutine(routineId: String, newBoundThreadId: String, at: Date)
    case advanceEpoch
}

public enum RoutineTaskRejectionReason: String, Equatable, Hashable, Sendable {
    case scopeMismatch, epochMismatch, invalidObservation, staleBinding
    case duplicateRun, staleOrOutOfOrderRun
    case taskNotFound, invalidVersion, staleVersion, alreadyArchived
    case threadMismatch, notActivelyHandled, ambiguousFirstThreadObservation, staleThreadSnapshot
    case noChange
}

public struct RoutineTaskChangeSummary: Equatable, Sendable {
    public var createdTaskIDs: [RoutineTaskIdentity] = []
    public var updatedTaskIDs: [RoutineTaskIdentity] = []
    public var refreshedTaskIDs: [RoutineTaskIdentity] = []
    public var conflictedTaskIDs: [RoutineTaskIdentity] = []
    public var resolvedConflictTaskIDs: [RoutineTaskIdentity] = []
    public var ignoredStaleTaskIDs: [RoutineTaskIdentity] = []
    public var createdSuggestionIDs: [RoutineTaskSuggestionID] = []
    public var settledTaskIDs: [RoutineTaskIdentity] = []
    public var reopenedTaskIDs: [RoutineTaskIdentity] = []
    public var archivedTaskIDs: [RoutineTaskIdentity] = []

    public init() {}
}

public enum RoutineTaskReductionOutcome: Equatable, Sendable {
    case applied(RoutineTaskChangeSummary)
    case ignored(RoutineTaskRejectionReason)
}

public struct RoutineTaskReduction: Equatable, Sendable {
    public let state: RoutineTaskReducerState
    public let outcome: RoutineTaskReductionOutcome

    public init(state: RoutineTaskReducerState, outcome: RoutineTaskReductionOutcome) {
        self.state = state
        self.outcome = outcome
    }
}

// MARK: - Pure Reducer

public enum RoutineTaskReducer: Sendable {
    private static let maxVerifiedMailboxLength = 256

    private enum ResolvedMailbox {
        case scoped(RoutineTaskMailboxScope)
        case ambiguous
    }

    private enum SourceOrdering {
        case strictlyNewer, strictlyOlder, unordered
    }

    public static func reduce(_ state: RoutineTaskReducerState, action: RoutineTaskReducerAction) -> RoutineTaskReduction {
        var next = state
        let outcome = apply(action, to: &next)
        return RoutineTaskReduction(state: next, outcome: outcome)
    }

    @discardableResult
    public static func apply(_ action: RoutineTaskReducerAction, to state: inout RoutineTaskReducerState) -> RoutineTaskReductionOutcome {
        switch action {
        case .observeRun(let observation, let mailboxContext, let observedAt, let expectedScope, let expectedEpoch):
            return applyObserveRun(observation, mailboxContext: mailboxContext, observedAt: observedAt,
                                   expectedScope: expectedScope, expectedEpoch: expectedEpoch, to: &state)
        case .settle(let identity, let displayedVersion, let at):
            return applySettle(identity: identity, displayedVersion: displayedVersion, at: at, to: &state)
        case .reopen(let identity, let at):
            return applyReopen(identity: identity, at: at, to: &state)
        case .archive(let identity, let at):
            return applyArchive(identity: identity, at: at, to: &state)
        case .stageDraft(let identity, let version):
            return applyStageDraft(identity: identity, version: version, to: &state)
        case .clearDraft(let identity):
            return applyClearDraft(identity: identity, to: &state)
        case .confirmThreadLaunch(let identity, let threadId, let submittedVersion, let assumedInitiallyUnsettled, let at):
            return applyConfirmThreadLaunch(identity: identity, threadId: threadId, submittedVersion: submittedVersion,
                                            assumedInitiallyUnsettled: assumedInitiallyUnsettled, at: at, to: &state)
        case .confirmThreadSettle(let identity, let projectId, let threadId, let settledAt, let expectedHandledVersion, let at):
            return applyConfirmThreadSettle(identity: identity, projectId: projectId, threadId: threadId,
                                            settledAt: settledAt, expectedHandledVersion: expectedHandledVersion, at: at, to: &state)
        case .observeLinkedThreadStatus(let identity, let update, let at):
            return applyLinkedThreadUpdate(identity: identity, update: update, at: at, to: &state)
        case .observeLinkedThreadStatusForThread(let projectId, let threadId, let update, let at):
            return applyLinkedThreadUpdateForThread(projectId: projectId, threadId: threadId, update: update, at: at, to: &state)
        case .updateRoutineStatus(let routineId, let status, let detail, let at):
            guard isValidIdentifierToken(routineId) else { return .ignored(.invalidObservation) }
            var routine = state.routineStates[routineId] ?? RoutineTaskRoutineState(routineId: routineId)
            routine.status = status
            routine.statusDetail = detail
            routine.lastStatusChangedAt = at
            state.routineStates[routineId] = routine
            return .applied(RoutineTaskChangeSummary())
        case .rebindRoutine(let routineId, let newBoundThreadId, let at):
            guard isValidIdentifierToken(routineId), isValidIdentifierToken(newBoundThreadId) else {
                return .ignored(.invalidObservation)
            }
            var routine = state.routineStates[routineId] ?? RoutineTaskRoutineState(routineId: routineId)
            if routine.activeBoundThreadId == newBoundThreadId { return .ignored(.noChange) }
            if let previous = routine.activeBoundThreadId { routine.retiredBoundThreadIds.insert(previous) }
            routine.retiredBoundThreadIds.remove(newBoundThreadId)
            routine.activeBoundThreadId = newBoundThreadId
            routine.latestRunId = nil
            routine.latestCoverage = nil
            routine.latestIssues = []
            routine.lastObservedAt = nil
            routine.status = .rebound
            routine.statusDetail = nil
            routine.lastStatusChangedAt = at
            state.routineStates[routineId] = routine
            return .applied(RoutineTaskChangeSummary())
        case .advanceEpoch:
            state.epoch &+= 1
            return .applied(RoutineTaskChangeSummary())
        }
    }

    // MARK: - Observation Ingestion

    private static func applyObserveRun(
        _ observation: T3RoutineRunObservation,
        mailboxContext: RoutineTaskMailboxContext,
        observedAt: Date,
        expectedScope: RoutineTaskScope?,
        expectedEpoch: UInt64?,
        to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        if let expectedScope, expectedScope != state.scope { return .ignored(.scopeMismatch) }
        if let expectedEpoch, expectedEpoch != state.epoch { return .ignored(.epochMismatch) }
        guard observation.projectId == state.scope.projectId else { return .ignored(.scopeMismatch) }
        guard isValidIdentifierToken(observation.routineId),
              isValidIdentifierToken(observation.boundThreadId),
              isValidIdentifierToken(observation.runId),
              observation.promptPosition >= 0 else { return .ignored(.invalidObservation) }

        if let routine = state.routineStates[observation.routineId],
           routine.retiredBoundThreadIds.contains(observation.boundThreadId)
            || (routine.activeBoundThreadId != nil && routine.activeBoundThreadId != observation.boundThreadId) {
            return .ignored(.staleBinding)
        }

        let bindingKey = RoutineTaskBindingKey(routineId: observation.routineId, boundThreadId: observation.boundThreadId)
        let runInterval = RoutineTaskRunInterval.parse(startedAt: observation.startedAt, completedAt: observation.completedAt)
        if let rejection = advanceWatermark(for: bindingKey, observation: observation, runInterval: runInterval,
                                            observedAt: observedAt, in: &state) {
            return .ignored(rejection)
        }

        var routineState = state.routineStates[observation.routineId] ?? RoutineTaskRoutineState(routineId: observation.routineId)
        routineState.activeBoundThreadId = observation.boundThreadId
        routineState.latestRunId = observation.runId
        routineState.latestCoverage = observation.coverage
        routineState.latestIssues = observation.sourceIssues
        routineState.lastObservedAt = observedAt
        routineState.lastStatusChangedAt = observedAt

        var summary = RoutineTaskChangeSummary()

        switch observation.outcome {
        case .failed(let status):
            routineState.status = .failed
            routineState.statusDetail = status
            state.routineStates[observation.routineId] = routineState
            return .applied(summary)

        case .malformedEnvelope:
            routineState.status = .malformedReport
            routineState.statusDetail = nil
            state.routineStates[observation.routineId] = routineState
            return .applied(summary)

        case .proseOnly:
            routineState.status = .active
            routineState.statusDetail = nil
            state.routineStates[observation.routineId] = routineState
            return .applied(summary)

        case .extracted(let envelope):
            switch envelope.coverage {
            case .unavailable:
                routineState.status = .unavailable
                routineState.statusDetail = envelope.issues.first
                state.routineStates[observation.routineId] = routineState
                return .applied(summary)
            case .partial:
                routineState.status = .partialCoverage
                routineState.statusDetail = envelope.issues.first
            case .complete:
                routineState.status = .active
                routineState.statusDetail = nil
            }
            state.routineStates[observation.routineId] = routineState

            for suggestion in envelope.suggestions {
                recordSuggestion(suggestion, observation: observation, observedAt: observedAt, in: &state, summary: &summary)
            }

            switch resolveMailbox(mailboxContext, routineId: observation.routineId) {
            case .ambiguous:
                for finding in envelope.tasks {
                    let demoted = RoutineTaskSuggestion(
                        itemIndex: finding.itemIndex, source: finding.source, mailbox: nil,
                        threadId: finding.threadId, key: finding.key, title: finding.title,
                        summary: finding.summary, dueAt: finding.dueAt, revision: finding.revision,
                        sourceURL: finding.sourceURL, action: finding.action,
                        reasons: [.ambiguousMailbox], droppedFields: finding.droppedFields
                    )
                    recordSuggestion(demoted, observation: observation, observedAt: observedAt, in: &state, summary: &summary)
                }
                return .applied(summary)

            case .scoped(let mailboxScope):
                applyInRunConflicts(envelope.conflicts, mailboxScope: mailboxScope, observation: observation,
                                    runInterval: runInterval, observedAt: observedAt, in: &state, summary: &summary)
                for finding in envelope.tasks {
                    applyFinding(finding, mailboxScope: mailboxScope, observation: observation,
                                 runInterval: runInterval, observedAt: observedAt, in: &state, summary: &summary)
                }
                return .applied(summary)
            }
        }
    }

    private static func advanceWatermark(
        for key: RoutineTaskBindingKey, observation: T3RoutineRunObservation,
        runInterval: RoutineTaskRunInterval?, observedAt: Date, in state: inout RoutineTaskReducerState
    ) -> RoutineTaskRejectionReason? {
        if let existing = state.bindingWatermarks[key] {
            if existing.processedRunIds.contains(observation.runId) || existing.latestRunId == observation.runId {
                return .duplicateRun
            }
            if let existingOrdinal = existing.latestOrdinal, let incomingOrdinal = observation.ordinal,
               incomingOrdinal <= existingOrdinal {
                return .staleOrOutOfOrderRun
            }
            if observation.promptPosition <= existing.latestPromptPosition {
                return .staleOrOutOfOrderRun
            }
            var processed = existing.processedRunIds
            processed.insert(observation.runId)
            state.bindingWatermarks[key] = RoutineTaskBindingWatermark(
                latestRunId: observation.runId,
                latestOrdinal: observation.ordinal ?? existing.latestOrdinal,
                latestPromptPosition: observation.promptPosition,
                latestRunInterval: runInterval ?? existing.latestRunInterval,
                latestObservedAt: max(existing.latestObservedAt, observedAt),
                processedRunIds: processed
            )
        } else {
            state.bindingWatermarks[key] = RoutineTaskBindingWatermark(
                latestRunId: observation.runId,
                latestOrdinal: observation.ordinal,
                latestPromptPosition: observation.promptPosition,
                latestRunInterval: runInterval,
                latestObservedAt: observedAt,
                processedRunIds: [observation.runId]
            )
        }
        return nil
    }

    private static func recordSuggestion(
        _ suggestion: RoutineTaskSuggestion, observation: T3RoutineRunObservation,
        observedAt: Date, in state: inout RoutineTaskReducerState, summary: inout RoutineTaskChangeSummary
    ) {
        let id = suggestion.suggestionID(
            in: state.scope, routineId: observation.routineId,
            boundThreadId: observation.boundThreadId, runId: observation.runId
        )
        guard state.suggestionsByID[id] == nil else { return }
        state.suggestionsByID[id] = RoutineTaskSuggestionRecord(suggestionID: id, suggestion: suggestion, observedAt: observedAt)
        summary.createdSuggestionIDs.append(id)
    }

    private static func applyInRunConflicts(
        _ conflicts: [RoutineTaskKeyConflict], mailboxScope: RoutineTaskMailboxScope,
        observation: T3RoutineRunObservation, runInterval: RoutineTaskRunInterval?,
        observedAt: Date, in state: inout RoutineTaskReducerState, summary: inout RoutineTaskChangeSummary
    ) {
        guard !conflicts.isEmpty else { return }
        let conflictedKeys = Dictionary(grouping: conflicts, by: \.source).mapValues { Set($0.map(\.key)) }
        let provenance = makeProvenance(observation: observation, runInterval: runInterval, observedAt: observedAt)
        for (identity, var task) in state.tasksByID where
            identity.mailboxScope == mailboxScope && conflictedKeys[identity.source]?.contains(identity.obligationKey) == true {
            task.routineProvenance[observation.routineId] = provenance
            let ordering = sourceOrdering(incoming: provenance, comparedTo: task.lastConfirmedSource)
            if ordering != .strictlyOlder {
                task.lastSeenAt = max(task.lastSeenAt, observedAt)
                if task.triageState != .archived {
                    task.sourceConflict = RoutineTaskSourceConflict(
                        reason: .ambiguousDuplicateInRun,
                        reportingRoutineId: observation.routineId,
                        reportingBoundThreadId: observation.boundThreadId,
                        reportingRunId: observation.runId,
                        reportingRunInterval: runInterval,
                        detectedAt: observedAt
                    )
                    summary.conflictedTaskIDs.append(identity)
                }
            }
            state.tasksByID[identity] = task
        }
    }

    private static func applyFinding(
        _ finding: RoutineTaskFinding, mailboxScope: RoutineTaskMailboxScope,
        observation: T3RoutineRunObservation, runInterval: RoutineTaskRunInterval?,
        observedAt: Date, in state: inout RoutineTaskReducerState, summary: inout RoutineTaskChangeSummary
    ) {
        // Construct identity strictly from connector-resolved mailbox scope (never trust raw finding.mailbox).
        let identity = RoutineTaskIdentity(
            scope: state.scope, source: finding.source, mailboxScope: mailboxScope,
            threadId: finding.threadId, obligationKey: finding.key
        )
        let provenance = makeProvenance(
            observation: observation, runInterval: runInterval, observedAt: observedAt,
            revision: finding.revision, dueAt: finding.dueAt
        )

        guard var existing = state.tasksByID[identity] else {
            state.tasksByID[identity] = RoutineTaskRecord(
                identity: identity,
                source: RoutineTaskSourceSnapshot(
                    revision: finding.revision, dueAt: finding.dueAt, title: finding.title,
                    summary: finding.summary, sourceURL: finding.sourceURL, action: finding.action
                ),
                lastConfirmedSource: provenance,
                routineProvenance: [observation.routineId: provenance],
                firstSeenAt: observedAt, lastSeenAt: observedAt
            )
            summary.createdTaskIDs.append(identity)
            return
        }

        reconcileExistingTask(&existing, with: finding, observation: observation,
                              provenance: provenance, observedAt: observedAt, summary: &summary)
        state.tasksByID[identity] = existing
    }

    private static func reconcileExistingTask(
        _ existing: inout RoutineTaskRecord, with finding: RoutineTaskFinding,
        observation: T3RoutineRunObservation, provenance: RoutineTaskRoutineProvenance,
        observedAt: Date, summary: inout RoutineTaskChangeSummary
    ) {
        existing.routineProvenance[observation.routineId] = provenance
        let ordering = sourceOrdering(incoming: provenance, comparedTo: existing.lastConfirmedSource)
        if ordering == .strictlyOlder {
            summary.ignoredStaleTaskIDs.append(existing.identity)
            return
        }
        existing.lastSeenAt = max(existing.lastSeenAt, observedAt)

        // First revision establishes a baseline; missing/invalid optional fields preserve known data.
        // A newly supplied deadline matters. Opaque message IDs are compared only for equality.
        let revisionChanged = existing.source.revision != nil && finding.revision != nil
            && existing.source.revision != finding.revision
        let deadlineChanged = finding.dueAt != nil && existing.source.dueAt != finding.dueAt

        if !(revisionChanged || deadlineChanged) {
            if existing.source.revision == nil, let baseline = finding.revision {
                existing.source.revision = baseline
            }
            if let conflict = existing.sourceConflict, shouldClearConflictOnAgreement(conflict, incoming: provenance) {
                existing.sourceConflict = nil
                summary.resolvedConflictTaskIDs.append(existing.identity)
            }
            if existing.sourceConflict == nil {
                applyWordingRefresh(to: &existing.source, from: finding)
                if ordering == .strictlyNewer { existing.lastConfirmedSource = provenance }
            }
            summary.refreshedTaskIDs.append(existing.identity)
            return
        }

        guard ordering == .strictlyNewer else {
            if existing.triageState != .archived {
                existing.sourceConflict = RoutineTaskSourceConflict(
                    reason: .crossRoutineUnordered,
                    reportingRoutineId: observation.routineId,
                    reportingBoundThreadId: observation.boundThreadId,
                    reportingRunId: observation.runId,
                    reportingRunInterval: provenance.runInterval,
                    conflictingRevision: finding.revision,
                    conflictingDueAt: finding.dueAt,
                    detectedAt: observedAt
                )
                summary.conflictedTaskIDs.append(existing.identity)
            }
            return
        }

        if let conflict = existing.sourceConflict, conflict.reportingRoutineId != observation.routineId {
            let supersedes = provenance.runInterval.flatMap { incoming in
                conflict.reportingRunInterval.map { incoming.isStrictlyAfter($0) }
            } ?? false
            guard findingAgreesWithConflict(finding, conflict: conflict) || supersedes else {
                summary.conflictedTaskIDs.append(existing.identity)
                return
            }
            existing.sourceConflict = nil
            summary.resolvedConflictTaskIDs.append(existing.identity)
        } else if existing.sourceConflict != nil {
            existing.sourceConflict = nil
            summary.resolvedConflictTaskIDs.append(existing.identity)
        }

        // Increment version once per material change.
        existing.version += 1
        if let incomingRevision = finding.revision { existing.source.revision = incomingRevision }
        if let incomingDueAt = finding.dueAt { existing.source.dueAt = incomingDueAt }
        applyWordingRefresh(to: &existing.source, from: finding)
        existing.lastConfirmedSource = provenance
        existing.lastMaterialChangeAt = observedAt
        existing.handlingSawUnsettledThread = false
        existing.handledVersion = nil

        switch existing.triageState {
        case .archived:
            existing.isUpdated = false
        case .open, .settled:
            existing.triageState = .open
            existing.isUpdated = true
        }
        summary.updatedTaskIDs.append(existing.identity)
    }

    private static func makeProvenance(
        observation: T3RoutineRunObservation, runInterval: RoutineTaskRunInterval?, observedAt: Date,
        revision: String? = nil, dueAt: RoutineTaskDueDate? = nil
    ) -> RoutineTaskRoutineProvenance {
        RoutineTaskRoutineProvenance(
            routineId: observation.routineId, boundThreadId: observation.boundThreadId,
            latestRunId: observation.runId, latestOrdinal: observation.ordinal,
            latestPromptPosition: observation.promptPosition, runInterval: runInterval,
            lastSeenAt: observedAt, lastReportedRevision: revision, lastReportedDueAt: dueAt
        )
    }

    private static func sourceOrdering(
        incoming: RoutineTaskRoutineProvenance, comparedTo confirmed: RoutineTaskRoutineProvenance
    ) -> SourceOrdering {
        if incoming.routineId == confirmed.routineId && incoming.boundThreadId == confirmed.boundThreadId {
            return .strictlyNewer
        }
        guard let a = incoming.runInterval, let b = confirmed.runInterval else { return .unordered }
        if a.isStrictlyAfter(b) { return .strictlyNewer }
        if a.isStrictlyBefore(b) { return .strictlyOlder }
        return .unordered
    }

    private static func shouldClearConflictOnAgreement(
        _ conflict: RoutineTaskSourceConflict, incoming: RoutineTaskRoutineProvenance
    ) -> Bool {
        // Omitting a disputed field is not evidence that the two sources agree.
        if conflict.conflictingRevision != nil && incoming.lastReportedRevision == nil { return false }
        if conflict.conflictingDueAt != nil && incoming.lastReportedDueAt == nil { return false }
        if conflict.reportingRoutineId == incoming.routineId &&
            conflict.reportingBoundThreadId == incoming.boundThreadId { return true }
        if let a = incoming.runInterval, let b = conflict.reportingRunInterval { return a.isStrictlyAfter(b) }
        return false
    }

    private static func findingAgreesWithConflict(_ finding: RoutineTaskFinding, conflict: RoutineTaskSourceConflict) -> Bool {
        guard conflict.reason == .crossRoutineUnordered,
              conflict.conflictingRevision != nil || conflict.conflictingDueAt != nil else { return false }
        if let rev = conflict.conflictingRevision, finding.revision != rev { return false }
        if let due = conflict.conflictingDueAt, finding.dueAt != due { return false }
        return true
    }

    private static func applyWordingRefresh(to source: inout RoutineTaskSourceSnapshot, from finding: RoutineTaskFinding) {
        source.title = finding.title
        if let summary = finding.summary { source.summary = summary }
        if let sourceURL = finding.sourceURL { source.sourceURL = sourceURL }
        if let action = finding.reportedAction, !finding.droppedFields.contains(.action) { source.action = action }
    }

    private static func resolveMailbox(_ context: RoutineTaskMailboxContext, routineId: String) -> ResolvedMailbox {
        switch context {
        case .singleMailboxRoutine:
            return .scoped(.routine(routineId))
        case .ambiguous:
            return .ambiguous
        case .verified(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= maxVerifiedMailboxLength,
                  !trimmed.unicodeScalars.contains(where: {
                      $0.properties.isWhitespace || $0.value <= 0x1F || (0x7F...0x9F).contains($0.value)
                          || $0 == "," || $0 == ";"
                  }) else { return .ambiguous }
            return .scoped(.mailbox(trimmed))
        }
    }

    // MARK: - Local Decisions, Drafts & Linked Threads

    private static func applySettle(
        identity: RoutineTaskIdentity, displayedVersion: Int, at: Date, to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        guard task.triageState != .archived else { return .ignored(.alreadyArchived) }
        guard displayedVersion >= 1, displayedVersion <= task.version else { return .ignored(.invalidVersion) }
        if task.triageState == .settled, displayedVersion == task.version,
           task.acknowledgedVersion == displayedVersion, task.handledVersion == nil, !task.isUpdated {
            return .ignored(.noChange)
        }

        task.acknowledgedVersion = max(task.acknowledgedVersion ?? 0, displayedVersion)
        task.lastDecisionAt = at
        guard displayedVersion == task.version else {
            state.tasksByID[identity] = task
            return .ignored(.staleVersion)
        }

        settleTask(&task, at: at)
        state.tasksByID[identity] = task
        var summary = RoutineTaskChangeSummary()
        summary.settledTaskIDs.append(identity)
        return .applied(summary)
    }

    private static func applyReopen(
        identity: RoutineTaskIdentity, at: Date, to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        guard task.triageState != .archived else { return .ignored(.alreadyArchived) }
        if task.section == .open { return .ignored(.noChange) }

        task.triageState = .open
        task.handledVersion = nil
        task.handlingSawUnsettledThread = false
        task.isUpdated = false
        task.lastDecisionAt = at
        state.tasksByID[identity] = task
        var summary = RoutineTaskChangeSummary()
        summary.reopenedTaskIDs.append(identity)
        return .applied(summary)
    }

    private static func applyArchive(
        identity: RoutineTaskIdentity, at: Date, to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        if task.triageState == .archived { return .ignored(.alreadyArchived) }

        task.triageState = .archived
        task.handledVersion = nil
        task.handlingSawUnsettledThread = false
        task.isUpdated = false
        task.sourceConflict = nil
        task.lastDecisionAt = at
        state.tasksByID[identity] = task
        var summary = RoutineTaskChangeSummary()
        summary.archivedTaskIDs.append(identity)
        return .applied(summary)
    }

    private static func applyStageDraft(
        identity: RoutineTaskIdentity, version: Int, to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        guard version >= 1, version <= task.version else { return .ignored(.invalidVersion) }
        task.draftVersion = version
        state.tasksByID[identity] = task
        return .applied(RoutineTaskChangeSummary())
    }

    private static func applyClearDraft(
        identity: RoutineTaskIdentity, to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        guard task.draftVersion != nil else { return .ignored(.noChange) }
        task.draftVersion = nil
        state.tasksByID[identity] = task
        return .applied(RoutineTaskChangeSummary())
    }

    private static func applyConfirmThreadLaunch(
        identity: RoutineTaskIdentity, threadId: String, submittedVersion: Int,
        assumedInitiallyUnsettled: Bool, at: Date, to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        guard isValidIdentifierToken(threadId) else { return .ignored(.invalidObservation) }
        guard submittedVersion >= 1, submittedVersion <= task.version else { return .ignored(.invalidVersion) }

        // A retry or late delivery receipt must never restart handling after
        // a local decision, or replace a link that was already confirmed.
        if let linked = task.linkedThreadId {
            return .ignored(linked == threadId ? .noChange : .threadMismatch)
        }
        task.linkedThreadId = threadId
        task.linkedThreadSnapshot = nil
        task.linkedThreadAvailability = .unknown
        task.draftVersion = nil
        task.lastDecisionAt = at

        if task.triageState == .open && submittedVersion == task.version {
            task.handledVersion = submittedVersion
            task.handlingSawUnsettledThread = assumedInitiallyUnsettled
            task.isUpdated = false
        } else {
            task.handledVersion = nil
            task.handlingSawUnsettledThread = false
        }
        state.tasksByID[identity] = task
        return .applied(RoutineTaskChangeSummary())
    }

    private static func applyConfirmThreadSettle(
        identity: RoutineTaskIdentity, projectId: String, threadId: String,
        settledAt: String?, expectedHandledVersion: Int?, at: Date, to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard projectId == state.scope.projectId, identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        guard task.linkedThreadId == threadId else { return .ignored(.threadMismatch) }

        guard task.section == .inThread,
              expectedHandledVersion == nil || expectedHandledVersion == task.handledVersion else {
            return .ignored(.notActivelyHandled)
        }
        task.linkedThreadSnapshot = RoutineTaskLinkedThreadSnapshot(
            projectId: projectId, threadId: threadId, settled: true, settledAt: settledAt,
            archived: false, status: task.linkedThreadSnapshot?.status, updatedAt: task.linkedThreadSnapshot?.updatedAt
        )
        task.linkedThreadAvailability = .available

        settleTask(&task, at: at)
        state.tasksByID[identity] = task
        var summary = RoutineTaskChangeSummary()
        summary.settledTaskIDs.append(identity)
        return .applied(summary)
    }

    private static func applyLinkedThreadUpdate(
        identity: RoutineTaskIdentity, update: RoutineTaskLinkedThreadUpdate, at: Date,
        to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard identity.scope == state.scope else { return .ignored(.scopeMismatch) }
        guard var task = state.tasksByID[identity] else { return .ignored(.taskNotFound) }
        guard let linkedThreadId = task.linkedThreadId else { return .ignored(.threadMismatch) }

        switch update {
        case .unavailable:
            task.linkedThreadAvailability = .unavailable
            state.tasksByID[identity] = task
            return .applied(RoutineTaskChangeSummary())

        case .verified(let snapshot):
            guard snapshot.projectId == state.scope.projectId else { return .ignored(.scopeMismatch) }
            guard snapshot.threadId == linkedThreadId else { return .ignored(.threadMismatch) }

            let previous = task.linkedThreadSnapshot
            if let known = Self.snapshotTimestamp(previous),
               let observed = Self.snapshotTimestamp(snapshot),
               observed < known || (observed == known && snapshot.settled != previous?.settled && !snapshot.archived) {
                return .ignored(.staleThreadSnapshot)
            }
            task.linkedThreadSnapshot = snapshot
            task.linkedThreadAvailability = .available

            if snapshot.archived {
                task.handledVersion = nil
                task.handlingSawUnsettledThread = false
                state.tasksByID[identity] = task
                return .applied(RoutineTaskChangeSummary())
            }
            if !snapshot.settled {
                if task.section == .inThread { task.handlingSawUnsettledThread = true }
                state.tasksByID[identity] = task
                return .applied(RoutineTaskChangeSummary())
            }

            guard task.section == .inThread else {
                if task.triageState != .archived {
                    state.tasksByID[identity] = task
                }
                return .ignored(.staleThreadSnapshot)
            }
            guard task.handlingSawUnsettledThread else {
                task.linkedThreadAvailability = .unavailable
                state.tasksByID[identity] = task
                return .ignored(.ambiguousFirstThreadObservation)
            }
            guard previous?.settled != true else {
                state.tasksByID[identity] = task
                return .ignored(.staleThreadSnapshot)
            }

            settleTask(&task, at: at)
            state.tasksByID[identity] = task
            var summary = RoutineTaskChangeSummary()
            summary.settledTaskIDs.append(identity)
            return .applied(summary)
        }
    }

    private static func applyLinkedThreadUpdateForThread(
        projectId: String, threadId: String, update: RoutineTaskLinkedThreadUpdate, at: Date,
        to state: inout RoutineTaskReducerState
    ) -> RoutineTaskReductionOutcome {
        guard projectId == state.scope.projectId else { return .ignored(.scopeMismatch) }
        let identities = state.tasksByID.values
            .filter { $0.linkedThreadId == threadId }
            .map(\.identity)
            .sorted { $0.canonicalID < $1.canonicalID }
        guard !identities.isEmpty else { return .ignored(.taskNotFound) }

        var combined = RoutineTaskChangeSummary()
        var anyApplied = false
        var lastRejection: RoutineTaskRejectionReason = .noChange
        for identity in identities {
            switch applyLinkedThreadUpdate(identity: identity, update: update, at: at, to: &state) {
            case .applied(let part):
                anyApplied = true
                combined.settledTaskIDs.append(contentsOf: part.settledTaskIDs)
            case .ignored(let reason):
                lastRejection = reason
            }
        }
        return anyApplied ? .applied(combined) : .ignored(lastRejection)
    }

    private static func settleTask(_ task: inout RoutineTaskRecord, at: Date) {
        task.triageState = .settled
        task.acknowledgedVersion = task.version
        task.handledVersion = nil
        task.handlingSawUnsettledThread = false
        task.isUpdated = false
        task.lastDecisionAt = at
    }

    private static func snapshotTimestamp(_ snapshot: RoutineTaskLinkedThreadSnapshot?) -> Date? {
        guard let snapshot else { return nil }
        var latest: Date?
        for raw in [snapshot.updatedAt, snapshot.settledAt].compactMap({ $0 }) {
            if case .timestamp(let instant) = RoutineTaskDueDate.parse(raw) {
                latest = latest.map { max($0, instant) } ?? instant
            }
        }
        return latest
    }

    private static func isValidIdentifierToken(_ value: String) -> Bool {
        !value.isEmpty && value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }
}
