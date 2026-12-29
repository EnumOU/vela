import Foundation

public struct T3RoutineRun: Equatable, Identifiable, Sendable {
    public let id: String
    public let status: String
    public let startedAt: String?
    public let completedAt: String?
    public let manual: Bool
    public internal(set) var report: String? = nil
    public internal(set) var reportIsPartial = false
    public internal(set) var isPreviousReport = false
}

public struct T3RoutineHistoryCursor: Codable, Equatable, Hashable, Sendable {
    public let runId: String
    public let ordinal: Int?

    public init(runId: String, ordinal: Int? = nil) {
        self.runId = runId
        self.ordinal = ordinal
    }
}

public struct T3RoutineHistoryGap: Equatable, Sendable {
    public let missingCursor: T3RoutineHistoryCursor
    public let earliestAvailableRunId: String?
    public let earliestAvailableOrdinal: Int?

    public init(
        missingCursor: T3RoutineHistoryCursor,
        earliestAvailableRunId: String? = nil,
        earliestAvailableOrdinal: Int? = nil
    ) {
        self.missingCursor = missingCursor
        self.earliestAvailableRunId = earliestAvailableRunId
        self.earliestAvailableOrdinal = earliestAvailableOrdinal
    }
}

public enum T3RoutineHistoryIncompleteReason: Equatable, Sendable {
    /// A network, HTTP, RPC, or tool error interrupted reading an unseen run.
    case transportFailure(runId: String?, message: String)
    /// A matched local scheduler prompt inside or after the recent run window has no run metadata yet.
    case pendingMetadata(runId: String)
    /// A verified scheduler run has not reached a terminal status yet.
    case unfinishedRun(runId: String, status: String)
    /// The completed assistant answer is missing or could not be fully recovered and verified.
    case incompleteMessage(runId: String, itemId: String?, message: String)
    /// Backward pagination reached its page bound before reaching the supplied cursor or window boundary.
    case pageLimitReached
}

public struct T3RoutineRunObservation: Equatable, Identifiable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case extracted(RoutineTaskEnvelope)
        case proseOnly
        case malformedEnvelope(RoutineTaskExtractionFailure)
        case failed(status: String)
    }

    public var id: String { runId }
    public let routineId: String
    public let projectId: String
    public let boundThreadId: String
    public let runId: String
    public let ordinal: Int?
    public let promptPosition: Int
    public let assistantPosition: Int?
    public let assistantItemId: String?
    public let status: String
    public let startedAt: String?
    public let completedAt: String?
    public let manual: Bool
    public let isLatestRun: Bool
    public let presentationProse: String?
    public let outcome: Outcome

    public init(
        routineId: String,
        projectId: String,
        boundThreadId: String,
        runId: String,
        ordinal: Int? = nil,
        promptPosition: Int,
        assistantPosition: Int? = nil,
        assistantItemId: String? = nil,
        status: String,
        startedAt: String? = nil,
        completedAt: String? = nil,
        manual: Bool,
        isLatestRun: Bool,
        presentationProse: String? = nil,
        outcome: Outcome
    ) {
        self.routineId = routineId
        self.projectId = projectId
        self.boundThreadId = boundThreadId
        self.runId = runId
        self.ordinal = ordinal
        self.promptPosition = promptPosition
        self.assistantPosition = assistantPosition
        self.assistantItemId = assistantItemId
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.manual = manual
        self.isLatestRun = isLatestRun
        self.presentationProse = presentationProse
        self.outcome = outcome
    }

    public var cursor: T3RoutineHistoryCursor {
        T3RoutineHistoryCursor(runId: runId, ordinal: ordinal)
    }

    public var isPreviousReport: Bool { !isLatestRun }

    public var envelope: RoutineTaskEnvelope? {
        if case .extracted(let envelope) = outcome { return envelope }
        return nil
    }

    public var coverage: RoutineTaskCoverage? { envelope?.coverage }
    public var tasks: [RoutineTaskFinding] { envelope?.tasks ?? [] }
    public var suggestions: [RoutineTaskSuggestion] { envelope?.suggestions ?? [] }
    public var skippedItems: [RoutineTaskSkippedItem] { envelope?.skippedItems ?? [] }
    public var conflicts: [RoutineTaskKeyConflict] { envelope?.conflicts ?? [] }
    public var sourceIssues: [String] { envelope?.issues ?? [] }

    public var extractionFailure: RoutineTaskExtractionFailure? {
        if case .malformedEnvelope(let failure) = outcome { return failure }
        return nil
    }

    public var isFailedRun: Bool {
        if case .failed = outcome { return true }
        return false
    }
}

public struct T3RoutineLatestTurnSummary: Equatable, Sendable {
    public let runId: String
    public let ordinal: Int?
    /// True only when the latest matched scheduler run reached a terminal success status with
    /// a verified completed assistant reply and no malformed envelope failure.
    public let isCleanTerminalSuccess: Bool
    /// True only when no newer local chat turn or higher-ordinal run appeared on the thread
    /// after the matched scheduler turn.
    public let isThreadLatestTurn: Bool

    public init(
        runId: String,
        ordinal: Int? = nil,
        isCleanTerminalSuccess: Bool,
        isThreadLatestTurn: Bool
    ) {
        self.runId = runId
        self.ordinal = ordinal
        self.isCleanTerminalSuccess = isCleanTerminalSuccess
        self.isThreadLatestTurn = isThreadLatestTurn
    }
}

public struct T3RoutineHistoryResult: Equatable, Sendable {
    public let routineId: String
    public let projectId: String
    public let boundThreadId: String
    /// Verified terminal scheduler runs strictly after the supplied cursor (or in the available
    /// recent window on first import or after an irrecoverable history gap), ordered oldest first.
    public let observations: [T3RoutineRunObservation]
    /// Cursor advanced through the last run in `observations`, or unchanged when none were applied.
    public let nextCursor: T3RoutineHistoryCursor?
    /// Latest matched local scheduler run ID observed in the thread, even if failed, unfinished, or unresolved.
    public let latestRunId: String?
    /// Non-nil when the host's recent run window no longer reaches the supplied cursor.
    public let historyGap: T3RoutineHistoryGap?
    /// Non-nil when reading stopped before an unresolved run and must be retried.
    public let incompleteRead: T3RoutineHistoryIncompleteReason?
    /// Ephemeral recent ordinary reports decoded from the fetched thread pages (newest first).
    /// Remains available even when the cursor is current; never persisted.
    public let recentRuns: [T3RoutineRun]
    /// Verified state of the routine's latest matched scheduler turn on the thread (nil when
    /// the history read was incomplete or the latest scheduler run could not be verified).
    public let latestTurn: T3RoutineLatestTurnSummary?
    /// Optional settled status echoed by the top `t3_thread_read` page's thread metadata.
    public let threadSettled: Bool?
    /// Optional archived status echoed by the top `t3_thread_read` page's thread metadata.
    public let threadArchived: Bool?

    public init(
        routineId: String,
        projectId: String,
        boundThreadId: String,
        observations: [T3RoutineRunObservation],
        nextCursor: T3RoutineHistoryCursor?,
        latestRunId: String?,
        historyGap: T3RoutineHistoryGap? = nil,
        incompleteRead: T3RoutineHistoryIncompleteReason? = nil,
        recentRuns: [T3RoutineRun] = [],
        latestTurn: T3RoutineLatestTurnSummary? = nil,
        threadSettled: Bool? = nil,
        threadArchived: Bool? = nil
    ) {
        self.routineId = routineId
        self.projectId = projectId
        self.boundThreadId = boundThreadId
        self.observations = observations
        self.nextCursor = nextCursor
        self.latestRunId = latestRunId
        self.historyGap = historyGap
        self.incompleteRead = incompleteRead
        self.recentRuns = recentRuns
        self.latestTurn = latestTurn
        self.threadSettled = threadSettled
        self.threadArchived = threadArchived
    }

    public var isComplete: Bool { incompleteRead == nil }
    public var hasHistoryGap: Bool { historyGap != nil }

    /// The latest observation only when it corresponds to the thread's latest scheduler turn.
    /// Never returns an older run's observation as latest when a newer run is unresolved or unseen.
    public var latestObservation: T3RoutineRunObservation? {
        guard incompleteRead == nil, let last = observations.last, last.isLatestRun else {
            return nil
        }
        return last
    }

    /// The latest report-bearing observation only when the latest scheduler turn succeeded with a
    /// report or extracted envelope. Never presents an older report as latest after a newer failure.
    public var latestReportObservation: T3RoutineRunObservation? {
        guard let latest = latestObservation, !latest.isFailedRun,
              latest.presentationProse != nil || latest.envelope != nil else {
            return nil
        }
        return latest
    }
}

package enum ScheduleTrigger: String {
    case manual, scheduled

    package init?(messageID: String?, scheduleID: String) {
        let prefix = "scheduled-task-message:" + scheduleID + ":"
        guard let messageID, messageID.hasPrefix(prefix),
              let match = messageID.dropFirst(prefix.count).wholeMatch(of: #/[0-9]+:(manual|scheduled)/#)
        else { return nil }
        self.init(rawValue: String(match.1))
    }
}

/// Ephemeral per-thread page cache that coalesces identical concurrent page fetches
/// and reuses fetched pages across routines sharing a bound thread within one sync window.
public actor T3RoutineHistoryPageSession {
    private struct PageKey: Hashable, Sendable {
        let projectId: String
        let threadId: String
        let limit: Int
        let runLimit: Int
        let beforePosition: Int?
    }

    private var owner: T3MCPClient?
    private var pages: [PageKey: RoutineHistoryPage] = [:]
    private var inFlight: [PageKey: Task<RoutineHistoryPage, Error>] = [:]

    public init() {}

    fileprivate func fetch(
        client: T3MCPClient,
        projectId: String,
        threadId: String,
        limit: Int,
        runLimit: Int,
        beforePosition: Int?,
        loader: @escaping @Sendable () async throws -> RoutineHistoryPage
    ) async throws -> RoutineHistoryPage {
        guard owner == nil || owner === client else {
            throw T3MCPError.invalidResponse("Routine history session belongs to another connection.")
        }
        owner = client
        let key = PageKey(
            projectId: projectId,
            threadId: threadId,
            limit: limit,
            runLimit: runLimit,
            beforePosition: beforePosition
        )
        if let cached = pages[key] {
            return cached
        }
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task { try await loader() }
        inFlight[key] = task
        do {
            let page = try await task.value
            inFlight[key] = nil
            pages[key] = page
            return page
        } catch {
            inFlight[key] = nil
            throw error
        }
    }
}

private struct RoutineHistoryPage: Decodable, Sendable {
    struct Thread: Decodable, Sendable {
        let projectId: String
        let threadId: String
        let runCount: Int?
        let latestRunId: String?
        let settled: Bool?
        let archived: Bool?

        private enum CodingKeys: String, CodingKey {
            case projectId, threadId, runCount, latestRunId, settled, archived
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            projectId = try c.decode(String.self, forKey: .projectId)
            threadId = try c.decode(String.self, forKey: .threadId)
            runCount = try c.decodeIfPresent(Int.self, forKey: .runCount)
            latestRunId = try? c.decodeIfPresent(String.self, forKey: .latestRunId)
            settled = try? c.decodeIfPresent(Bool.self, forKey: .settled)
            archived = try? c.decodeIfPresent(Bool.self, forKey: .archived)
        }
    }

    struct Item: Decodable, Sendable {
        let itemId: String?
        let id: String?
        let runId: String?
        let messageId: String?
        let text: String?
        let textTruncated: Bool?
        let nextTextOffset: Int?
        let position: Int
        let type: String
        let sourceThreadId: String?
        let visibility: String?
        let status: String?

        var resolvedItemId: String? {
            if let itemId, !itemId.isEmpty { return itemId }
            if let id, !id.isEmpty { return id }
            return nil
        }

        // Task import requires explicit provenance. The ordinary report reader also
        // supports legacy pages without these fields.
        func isVerified(in threadId: String) -> Bool {
            sourceThreadId == threadId && visibility == "local" && status == "completed"
        }

        var isTruncated: Bool {
            nextTextOffset != nil || textTruncated == true
        }
    }

    struct Run: Decodable, Equatable, Sendable {
        let runId: String
        let ordinal: Int?
        let status: String
        let startedAt: String?
        let completedAt: String?
    }

    let thread: Thread
    let view: String?
    let items: [Item]?
    let recentRuns: [Run]?
    let earlierPosition: Int?

    static func isLocal(_ item: Item, threadId: String) -> Bool {
        (item.sourceThreadId == nil || item.sourceThreadId == threadId) &&
            (item.visibility == nil || item.visibility == "local")
    }

    static func isCompleted(_ item: Item) -> Bool {
        item.status == nil || item.status == "completed"
    }

    func runs(scheduleID: String) -> [T3RoutineRun] {
        let metadata = Dictionary(grouping: recentRuns ?? [], by: \.runId)
            .compactMapValues { $0.count == 1 ? $0.first : nil }
        return Self.runs(scheduleID: scheduleID, threadId: thread.threadId, items: items ?? [], metadata: metadata)
    }

    static func runs(
        scheduleID: String, threadId: String, items allItems: [Item],
        metadata: [String: Run], recoveredTexts: [String: String] = [:]
    ) -> [T3RoutineRun] {
        let prompts = allItems.filter {
            $0.type == "user_message" && Self.isLocal($0, threadId: threadId) && Self.isCompleted($0)
        }
        let matchedPrompts = prompts.compactMap { prompt -> (Item, ScheduleTrigger)? in
            guard let trigger = ScheduleTrigger(messageID: prompt.messageId, scheduleID: scheduleID) else { return nil }
            return (prompt, trigger)
        }

        // A bound thread also accepts ordinary Chat turns. Only a scheduler
        // receipt and unambiguous run metadata establish the trigger.
        let byRun = Dictionary(grouping: prompts, by: \.runId)
        let receipts = Dictionary(grouping: matchedPrompts) { $0.0.messageId }
        let latest = matchedPrompts.map(\.0.position).max()
        return matchedPrompts.sorted { $0.0.position > $1.0.position }.compactMap { prompt, trigger in
            guard let id = prompt.runId, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  byRun[id]?.count == 1, receipts[prompt.messageId]?.count == 1,
                  let run = metadata[id], !run.status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }

            var result = T3RoutineRun(id: id, status: run.status, startedAt: run.startedAt,
                                      completedAt: run.completedAt, manual: trigger == .manual)
            if RoutineHistoryReader.terminalSuccessStatuses.contains(run.status.lowercased()),
               let answer = allItems.filter({
                   $0.type == "assistant_message" && $0.runId == id && Self.isLocal($0, threadId: threadId) &&
                       Self.isCompleted($0) && $0.position > prompt.position
               }).max(by: { $0.position < $1.position }),
               let text = (recoveredTexts[id] ?? answer.text)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                result.report = text
                result.reportIsPartial = recoveredTexts[id] == nil && answer.isTruncated
                result.isPreviousReport = prompt.position != latest
            }
            return result
        }
    }
}

private struct RoutineHistoryReader {
    static let defaultMessageLimit = 64
    static let defaultRunLimit = 32
    static let maxRunLimit = 50
    static let maxCharsPerItem = 20_000
    static let maxPages = 20

    static let terminalSuccessStatuses: Set<String> = ["completed", "succeeded"]
    static let terminalFailureStatuses: Set<String> = ["failed", "cancelled", "canceled", "interrupted", "rolled_back"]

    let routine: T3ScheduledRoutine
    let projectId: String
    let threadId: String

    static func isValidScopeToken(_ value: String) -> Bool {
        !value.isEmpty && value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    static func decodeVerifiedPage(_ value: Any, projectId: String, threadId: String) throws -> RoutineHistoryPage {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let page = try? JSONDecoder().decode(RoutineHistoryPage.self, from: data),
              page.view == nil || page.view == "messages",
              page.thread.projectId == projectId,
              page.thread.threadId == threadId else {
            throw T3MCPError.invalidResponse("Could not verify the routine’s thread history.")
        }
        return page
    }

    func read(
        isolation: isolated (any Actor)? = #isolation,
        since cursor: T3RoutineHistoryCursor?,
        fetchPage: (Int, Int, Int?) async throws -> RoutineHistoryPage,
        fetchFullText: (T3ThreadMessage, String, String, String) async throws -> String
    ) async throws -> T3RoutineHistoryResult {
        if let cursor, !Self.isValidScopeToken(cursor.runId) {
            throw T3MCPError.invalidResponse("Invalid routine history cursor.")
        }

        var itemsByPosition: [Int: RoutineHistoryPage.Item] = [:]
        var positionByItemId: [String: Int] = [:]
        var runsById: [String: RoutineHistoryPage.Run] = [:]
        var ambiguousRunIds: Set<String> = []
        var currentRunLimit = Self.defaultRunLimit
        var latestPageRunCount = 0
        var threadRunCount: Int?
        var threadLatestRunId: String?
        var threadSettled: Bool?
        var threadArchived: Bool?
        var maxObservedRunOrdinal: Int?
        var nextBeforePosition: Int?
        var reachedBeginningOfThread = false
        var reachedPageLimit = false
        var forceRunLimitRefresh = false
        var pagesFetched = 0

        func mergeItems(_ items: [RoutineHistoryPage.Item], isTopRefresh: Bool) throws {
            for item in items {
                guard item.position >= 0 else {
                    throw T3MCPError.invalidResponse("Invalid message position in routine history.")
                }
                if let existing = itemsByPosition[item.position] {
                    guard existing.type == item.type,
                          existing.runId == item.runId,
                          existing.messageId == item.messageId,
                          existing.sourceThreadId == item.sourceThreadId,
                          existing.visibility == item.visibility,
                          existing.resolvedItemId == nil || item.resolvedItemId == nil
                            || existing.resolvedItemId == item.resolvedItemId else {
                        throw T3MCPError.invalidResponse("Conflicting overlapping routine history page.")
                    }
                    if isTopRefresh || (existing.resolvedItemId == nil && item.resolvedItemId != nil) {
                        itemsByPosition[item.position] = item
                    }
                } else {
                    itemsByPosition[item.position] = item
                }
                if let itemId = item.resolvedItemId {
                    if let previousPosition = positionByItemId[itemId], previousPosition != item.position {
                        throw T3MCPError.invalidResponse("Duplicate item ID at conflicting positions.")
                    }
                    positionByItemId[itemId] = item.position
                }
            }
        }

        func mergeRuns(_ runs: [RoutineHistoryPage.Run], isTopRefresh: Bool) {
            let grouped = Dictionary(grouping: runs, by: \.runId)
            for (runId, matches) in grouped {
                guard Self.isValidScopeToken(runId) else { continue }
                guard matches.count == 1, let run = matches.first else {
                    ambiguousRunIds.insert(runId)
                    runsById.removeValue(forKey: runId)
                    continue
                }
                if ambiguousRunIds.contains(runId) { continue }
                if let existing = runsById[runId] {
                    if (existing.ordinal != nil && run.ordinal != nil && existing.ordinal != run.ordinal)
                        || existing.status != run.status {
                        ambiguousRunIds.insert(runId)
                        runsById.removeValue(forKey: runId)
                        continue
                    }
                    if isTopRefresh {
                        runsById[runId] = run
                    }
                } else {
                    runsById[runId] = run
                }
            }
        }

        func currentItemsSorted() -> [RoutineHistoryPage.Item] {
            itemsByPosition.values.sorted { $0.position < $1.position }
        }

        func matchedPrompts(in items: [RoutineHistoryPage.Item]) -> [(item: RoutineHistoryPage.Item, trigger: ScheduleTrigger)] {
            items.compactMap { item in
                guard item.type == "user_message",
                      item.isVerified(in: threadId),
                      let trigger = ScheduleTrigger(messageID: item.messageId, scheduleID: routine.id) else {
                    return nil
                }
                return (item, trigger)
            }
        }

        func cursorState(in items: [RoutineHistoryPage.Item]) -> (
            reached: Bool,
            hasMetadata: Bool,
            promptPosition: Int?,
            ordinalMismatch: Bool
        ) {
            guard let cursor else { return (false, false, nil, false) }
            let prompts = matchedPrompts(in: items)
            let cursorPrompt = prompts
                .filter { $0.item.runId == cursor.runId }
                .max(by: { $0.item.position < $1.item.position })
            let cursorRun = runsById[cursor.runId]
            let hasMetadata = cursorRun != nil || ambiguousRunIds.contains(cursor.runId)
            if let cursorPrompt, let cursorRun {
                if let expected = cursor.ordinal, let actual = cursorRun.ordinal, expected != actual {
                    return (false, true, cursorPrompt.item.position, true)
                }
                return (true, true, cursorPrompt.item.position, false)
            }
            return (false, hasMetadata, cursorPrompt?.item.position, false)
        }

        func oldestKnownRunPosition(in items: [RoutineHistoryPage.Item]) -> Int? {
            items.first { item in
                guard let runId = item.runId else { return false }
                return runsById[runId] != nil || ambiguousRunIds.contains(runId)
            }?.position
        }

        while true {
            try Task.checkCancellation()
            if pagesFetched >= Self.maxPages {
                reachedPageLimit = true
                break
            }

            let isTopRefresh = forceRunLimitRefresh
            let requestBefore = isTopRefresh ? nil : nextBeforePosition
            forceRunLimitRefresh = false

            let page = try await fetchPage(Self.defaultMessageLimit, currentRunLimit, requestBefore)
            pagesFetched += 1

            guard let items = page.items else {
                throw T3MCPError.invalidResponse("Missing routine history messages.")
            }
            try mergeItems(items, isTopRefresh: isTopRefresh)
            if let pageRuns = page.recentRuns {
                mergeRuns(pageRuns, isTopRefresh: isTopRefresh)
                latestPageRunCount = pageRuns.count
                for run in pageRuns {
                    if let ord = run.ordinal {
                        maxObservedRunOrdinal = max(maxObservedRunOrdinal ?? ord, ord)
                    }
                }
            }
            if requestBefore == nil {
                threadRunCount = page.thread.runCount
                if let rawLatest = page.thread.latestRunId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawLatest.isEmpty {
                    threadLatestRunId = rawLatest
                } else {
                    threadLatestRunId = nil
                }
                threadSettled = page.thread.settled
                threadArchived = page.thread.archived
            }

            if !isTopRefresh {
                // T3's hasMore describes newer messages, even on the oldest page.
                // Only earlierPosition is a cursor for backward reads.
                if let before = requestBefore, page.earlierPosition == nil,
                   !items.contains(where: { $0.position < before }) {
                    throw T3MCPError.invalidResponse("Missing earlier routine history messages.")
                }
                if let earlier = page.earlierPosition {
                    guard earlier >= 0, earlier < (requestBefore ?? Int.max) else {
                        throw T3MCPError.invalidResponse("Invalid routine history page boundary.")
                    }
                    nextBeforePosition = earlier
                } else {
                    reachedBeginningOfThread = true
                    nextBeforePosition = nil
                }
            }

            let sortedItems = currentItemsSorted()
            let state = cursorState(in: sortedItems)
            let allLocalUsers = sortedItems.filter {
                $0.type == "user_message" && RoutineHistoryPage.isLocal($0, threadId: threadId)
            }
            let usersByRun = Dictionary(grouping: allLocalUsers) { $0.runId ?? "" }
            let prompts = matchedPrompts(in: sortedItems)

            let hasUnmatchedPromptAfterCursor = prompts.contains { prompt, _ in
                if state.reached, let cursorPos = state.promptPosition, prompt.position <= cursorPos {
                    return false
                }
                guard let runId = prompt.runId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !runId.isEmpty, Self.isValidScopeToken(runId),
                      usersByRun[runId]?.count == 1,
                      !ambiguousRunIds.contains(runId) else {
                    return false
                }
                return runsById[runId] == nil
            }

            let runWindowPotentiallyCapped = latestPageRunCount >= currentRunLimit
                || (threadRunCount ?? 0) > latestPageRunCount
            let needsRunLimitEscalation = currentRunLimit < Self.maxRunLimit
                && runWindowPotentiallyCapped
                && ((!state.hasMetadata && (cursor != nil || nextBeforePosition != nil))
                    || hasUnmatchedPromptAfterCursor)

            if needsRunLimitEscalation {
                currentRunLimit = Self.maxRunLimit
                if nextBeforePosition != nil && !state.reached && !state.ordinalMismatch {
                    continue
                } else {
                    forceRunLimitRefresh = true
                    continue
                }
            }

            if state.reached {
                break
            }
            if reachedBeginningOfThread || nextBeforePosition == nil {
                break
            }

            if latestPageRunCount >= Self.maxRunLimit,
               let minKnownPos = oldestKnownRunPosition(in: sortedItems) {
                let crossedBelowWindow = sortedItems.contains { item in
                    guard item.type == "user_message",
                          item.position < minKnownPos,
                          let runId = item.runId?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !runId.isEmpty else {
                        return false
                    }
                    return runsById[runId] == nil && !ambiguousRunIds.contains(runId)
                }
                if crossedBelowWindow {
                    break
                }
            }
        }

        // Reject duplicate non-nil ordinals shared across distinct run IDs as ambiguous.
        let runsWithOrdinal = runsById.values.filter { $0.ordinal != nil }
        for (_, group) in Dictionary(grouping: runsWithOrdinal, by: { $0.ordinal! }) where group.count > 1 {
            for run in group {
                ambiguousRunIds.insert(run.runId)
                runsById.removeValue(forKey: run.runId)
            }
        }

        let sortedItems = currentItemsSorted()
        let allLocalUsers = sortedItems.filter {
            $0.type == "user_message" && RoutineHistoryPage.isLocal($0, threadId: threadId)
        }
        let usersByRun = Dictionary(grouping: allLocalUsers) { $0.runId ?? "" }
        let allMatched = matchedPrompts(in: sortedItems)
        let receipts = Dictionary(grouping: allMatched) { $0.item.messageId }

        let latestMatchedPrompt = allMatched.max(by: { $0.item.position < $1.item.position })
        let latestMatchedPromptPosition = latestMatchedPrompt?.item.position
        let latestRunId: String? = latestMatchedPrompt?.item.runId.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let finalCursorState = cursorState(in: sortedItems)
        if reachedPageLimit && !finalCursorState.reached {
            return T3RoutineHistoryResult(
                routineId: routine.id,
                projectId: projectId,
                boundThreadId: threadId,
                observations: [],
                nextCursor: cursor,
                latestRunId: latestRunId,
                historyGap: nil,
                incompleteRead: .pageLimitReached,
                recentRuns: buildRecentRuns(from: sortedItems, runsById: runsById)
            )
        }

        let oldestKnownPos = oldestKnownRunPosition(in: sortedItems)
        let historyGap: T3RoutineHistoryGap?
        if let cursor, !finalCursorState.reached {
            // A temporary metadata omission is not proof that the cursor expired.
            if !finalCursorState.hasMetadata && latestPageRunCount < Self.maxRunLimit {
                return T3RoutineHistoryResult(
                    routineId: routine.id, projectId: projectId, boundThreadId: threadId,
                    observations: [], nextCursor: cursor, latestRunId: latestRunId,
                    incompleteRead: .pendingMetadata(runId: cursor.runId),
                    recentRuns: buildRecentRuns(from: sortedItems, runsById: runsById)
                )
            }
            let earliestRun = earliestAvailableRun(in: runsById, items: sortedItems)
            historyGap = T3RoutineHistoryGap(
                missingCursor: cursor,
                earliestAvailableRunId: earliestRun?.runId,
                earliestAvailableOrdinal: earliestRun?.ordinal
            )
        } else {
            historyGap = nil
        }

        let effectiveCursorOrdinal: Int? = {
            guard let cursor else { return nil }
            if let ord = cursor.ordinal { return ord }
            return runsById[cursor.runId]?.ordinal
        }()

        // Select unseen candidate prompts in the verified window.
        var candidates: [(item: RoutineHistoryPage.Item, trigger: ScheduleTrigger, ordinal: Int?)] = allMatched.compactMap { prompt, trigger in
            let runId = prompt.runId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ordinal = runId.flatMap { runsById[$0]?.ordinal }

            if let cursor {
                if runId == cursor.runId { return nil }
                if let cursorPos = finalCursorState.promptPosition {
                    guard prompt.position > cursorPos else { return nil }
                }
                if let cursorOrd = effectiveCursorOrdinal, let runOrd = ordinal, runOrd <= cursorOrd {
                    return nil
                }
            }
            return (prompt, trigger, ordinal)
        }

        // The prompts are already in timeline order. Use run order only when
        // every candidate has metadata so pending runs remain a retry boundary.
        if candidates.allSatisfy({ $0.ordinal != nil }) {
            candidates.sort { $0.ordinal! < $1.ordinal! }
        }

        var observations: [T3RoutineRunObservation] = []
        var recoveredTexts: [String: String] = [:]
        var incompleteRead: T3RoutineHistoryIncompleteReason?
        var seenRunIds = Set<String>()

        for candidate in candidates {
            let prompt = candidate.item
            let trigger = candidate.trigger

            guard receipts[prompt.messageId]?.count == 1, let rawRunId = prompt.runId else { continue }
            let runId = rawRunId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !runId.isEmpty, Self.isValidScopeToken(runId) else { continue }
            guard usersByRun[runId]?.count == 1, !ambiguousRunIds.contains(runId) else { continue }
            guard seenRunIds.insert(runId).inserted else { continue }

            guard let run = runsById[runId] else {
                // Missing run metadata strictly older than every run in `recentRuns` has expired
                // out of the host's recent run window. Missing metadata inside or newer than the
                // window is pending and must remain retryable.
                if latestPageRunCount >= Self.maxRunLimit, let oldestKnownPos, prompt.position < oldestKnownPos {
                    continue
                }
                incompleteRead = .pendingMetadata(runId: runId)
                break
            }

            let normalizedStatus = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            let isLatest = prompt.position == latestMatchedPromptPosition

            if Self.terminalFailureStatuses.contains(normalizedStatus) {
                observations.append(T3RoutineRunObservation(
                    routineId: routine.id,
                    projectId: projectId,
                    boundThreadId: threadId,
                    runId: runId,
                    ordinal: run.ordinal,
                    promptPosition: prompt.position,
                    assistantPosition: nil,
                    assistantItemId: nil,
                    status: run.status,
                    startedAt: run.startedAt,
                    completedAt: run.completedAt,
                    manual: trigger == .manual,
                    isLatestRun: isLatest,
                    presentationProse: nil,
                    outcome: .failed(status: run.status)
                ))
                continue
            }

            guard Self.terminalSuccessStatuses.contains(normalizedStatus) else {
                incompleteRead = .unfinishedRun(runId: runId, status: run.status)
                break
            }

            let answer = sortedItems.filter {
                $0.type == "assistant_message"
                    && $0.runId == runId
                    && $0.isVerified(in: threadId)
                    && $0.position > prompt.position
            }.max(by: { $0.position < $1.position })

            guard let answer, let initialText = answer.text, !initialText.isEmpty else {
                incompleteRead = .incompleteMessage(
                    runId: runId, itemId: answer?.resolvedItemId,
                    message: "The completed routine answer is unavailable."
                )
                break
            }

            // Recover full text for every unseen truncated candidate before trimming or decoding.
            let rawText: String
            if answer.isTruncated {
                let message = T3ThreadMessage(
                    itemId: answer.resolvedItemId,
                    role: answer.type,
                    text: initialText,
                    createdAt: nil,
                    position: answer.position,
                    runId: runId,
                    nextTextOffset: answer.nextTextOffset,
                    textTruncated: answer.textTruncated
                )
                do {
                    rawText = try await fetchFullText(message, threadId, projectId, runId)
                    recoveredTexts[runId] = rawText
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as T3OAuthError {
                    throw error
                } catch T3MCPError.unauthorized {
                    throw T3MCPError.unauthorized
                } catch T3MCPError.invalidResponse(let detail) {
                    incompleteRead = .incompleteMessage(runId: runId, itemId: answer.resolvedItemId, message: detail)
                    break
                } catch {
                    incompleteRead = .transportFailure(runId: runId, message: error.localizedDescription)
                    break
                }
            } else {
                rawText = initialText
            }

            let extraction = RoutineTaskExtractor.extract(from: rawText)
            let cleanedProse = RoutineTaskExtractor.displayText(from: rawText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let presentationProse = cleanedProse.isEmpty ? nil : cleanedProse

            let outcome: T3RoutineRunObservation.Outcome
            switch extraction {
            case .extracted(let envelope):
                outcome = .extracted(envelope)
            case .absent:
                outcome = .proseOnly
            case .invalid(let failure):
                outcome = .malformedEnvelope(failure)
            }

            observations.append(T3RoutineRunObservation(
                routineId: routine.id,
                projectId: projectId,
                boundThreadId: threadId,
                runId: runId,
                ordinal: run.ordinal,
                promptPosition: prompt.position,
                assistantPosition: answer.position,
                assistantItemId: answer.resolvedItemId,
                status: run.status,
                startedAt: run.startedAt,
                completedAt: run.completedAt,
                manual: trigger == .manual,
                isLatestRun: isLatest,
                presentationProse: presentationProse,
                outcome: outcome
            ))
        }

        let nextCursor = observations.last?.cursor ?? cursor
        let latestTurn: T3RoutineLatestTurnSummary? = {
            guard incompleteRead == nil,
                  let prompt = latestMatchedPrompt?.item,
                  receipts[prompt.messageId]?.count == 1,
                  let runId = latestRunId,
                  Self.isValidScopeToken(runId),
                  usersByRun[runId]?.count == 1,
                  !ambiguousRunIds.contains(runId),
                  let run = runsById[runId] else {
                return nil
            }
            let normalizedStatus = run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let answer = sortedItems.filter {
                $0.type == "assistant_message"
                    && $0.runId == runId
                    && $0.isVerified(in: threadId)
                    && $0.position > prompt.position
            }.max(by: { $0.position < $1.position })
            let hasCompletedAnswer = answer?.text?.isEmpty == false

            let latestObservation = observations.last(where: { $0.runId == runId })
            let observationClean: Bool = {
                guard let latestObservation else { return true }
                return !latestObservation.isFailedRun && latestObservation.extractionFailure == nil
            }()
            let isCleanTerminalSuccess = Self.terminalSuccessStatuses.contains(normalizedStatus)
                && hasCompletedAnswer
                && observationClean

            let threadLatestMatches = threadLatestRunId.map { $0 == runId } ?? true
            let noHigherOrdinal: Bool = {
                guard let runOrdinal = run.ordinal, let maxOrdinal = maxObservedRunOrdinal else { return true }
                return runOrdinal >= maxOrdinal
            }()
            let hasLocalActivityAfterTurn = sortedItems.contains { item in
                guard item.position > prompt.position,
                      RoutineHistoryPage.isLocal(item, threadId: threadId) else {
                    return false
                }
                let loweredType = item.type.lowercased()
                let isUserMessage = loweredType == "user_message" || loweredType == "user"
                let isMessage = isUserMessage
                    || loweredType == "assistant_message"
                    || loweredType == "assistant"
                    || loweredType == "agent_message"
                    || loweredType == "agent"
                    || loweredType == "model"
                if isMessage {
                    return isUserMessage || item.runId != runId
                }
                if let itemRun = item.runId?.trimmingCharacters(in: .whitespacesAndNewlines), !itemRun.isEmpty {
                    return itemRun != runId
                }
                return false
            }

            return T3RoutineLatestTurnSummary(
                runId: runId,
                ordinal: run.ordinal,
                isCleanTerminalSuccess: isCleanTerminalSuccess,
                isThreadLatestTurn: threadLatestMatches && noHigherOrdinal && !hasLocalActivityAfterTurn
            )
        }()

        return T3RoutineHistoryResult(
            routineId: routine.id,
            projectId: projectId,
            boundThreadId: threadId,
            observations: observations,
            nextCursor: nextCursor,
            latestRunId: latestRunId,
            historyGap: historyGap,
            incompleteRead: incompleteRead,
            recentRuns: buildRecentRuns(from: sortedItems, runsById: runsById, recoveredTexts: recoveredTexts),
            latestTurn: latestTurn,
            threadSettled: threadSettled,
            threadArchived: threadArchived
        )
    }

    private func buildRecentRuns(
        from items: [RoutineHistoryPage.Item],
        runsById: [String: RoutineHistoryPage.Run],
        recoveredTexts: [String: String] = [:]
    ) -> [T3RoutineRun] {
        RoutineHistoryPage.runs(scheduleID: routine.id, threadId: threadId, items: items,
                                metadata: runsById, recoveredTexts: recoveredTexts)
    }

    private func earliestAvailableRun(
        in runsById: [String: RoutineHistoryPage.Run],
        items: [RoutineHistoryPage.Item]
    ) -> RoutineHistoryPage.Run? {
        let withOrdinal = runsById.values.filter { $0.ordinal != nil }
        if let minByOrdinal = withOrdinal.min(by: {
            if $0.ordinal! != $1.ordinal! { return $0.ordinal! < $1.ordinal! }
            return $0.runId < $1.runId
        }) {
            return minByOrdinal
        }
        var firstPosByRun: [String: Int] = [:]
        for item in items {
            if let runId = item.runId, firstPosByRun[runId] == nil, runsById[runId] != nil {
                firstPosByRun[runId] = item.position
            }
        }
        return runsById.values.min { lhs, rhs in
            let lp = firstPosByRun[lhs.runId] ?? Int.max
            let rp = firstPosByRun[rhs.runId] ?? Int.max
            if lp != rp { return lp < rp }
            return lhs.runId < rhs.runId
        }
    }
}

extension T3MCPClient {
    public func recentRoutineRuns(for routine: T3ScheduledRoutine) async throws -> [T3RoutineRun] {
        guard let project = routine.projectId, let thread = routine.boundThreadId,
              [project, thread, routine.id].allSatisfy(RoutineHistoryReader.isValidScopeToken) else {
            throw T3MCPError.invalidResponse("Missing or invalid routine scope.")
        }
        let value = try await callToolRaw(name: "t3_thread_read", arguments: [
            "threadId": thread, "view": "messages", "limit": 64, "runLimit": 32, "maxCharsPerItem": 20_000
        ])
        return try Self.decodeRoutineHistory(value, routine: routine)
    }

    private func fetchVerifiedRoutineHistoryPage(
        projectId: String,
        threadId: String,
        limit: Int,
        runLimit: Int,
        beforePosition: Int?
    ) async throws -> RoutineHistoryPage {
        var arguments: [String: Any] = [
            "threadId": threadId,
            "view": "messages",
            "limit": limit,
            "runLimit": runLimit,
            "maxCharsPerItem": RoutineHistoryReader.maxCharsPerItem
        ]
        if let beforePosition {
            arguments["beforePosition"] = beforePosition
        }
        let raw = try await callToolRaw(name: "t3_thread_read", arguments: arguments)
        return try RoutineHistoryReader.decodeVerifiedPage(raw, projectId: projectId, threadId: threadId)
    }

    /// Reads verified scheduler run observations for `routine` strictly after `cursor` (or the
    /// available recent window on first import or after an irrecoverable history gap).
    /// This is the sole entry point for extracting tasks from routine history.
    public func readRoutineHistory(
        for routine: T3ScheduledRoutine,
        since cursor: T3RoutineHistoryCursor? = nil,
        pageSession: T3RoutineHistoryPageSession? = nil
    ) async throws -> T3RoutineHistoryResult {
        guard let project = routine.projectId, let thread = routine.boundThreadId,
              [project, thread, routine.id].allSatisfy(RoutineHistoryReader.isValidScopeToken) else {
            throw T3MCPError.invalidResponse("Missing or invalid routine scope.")
        }
        let reader = RoutineHistoryReader(routine: routine, projectId: project, threadId: thread)
        return try await reader.read(
            since: cursor,
            fetchPage: { limit, runLimit, beforePosition in
                if let pageSession {
                    return try await pageSession.fetch(
                        client: self,
                        projectId: project,
                        threadId: thread,
                        limit: limit,
                        runLimit: runLimit,
                        beforePosition: beforePosition
                    ) {
                        try await self.fetchVerifiedRoutineHistoryPage(
                            projectId: project,
                            threadId: thread,
                            limit: limit,
                            runLimit: runLimit,
                            beforePosition: beforePosition
                        )
                    }
                }
                return try await self.fetchVerifiedRoutineHistoryPage(
                    projectId: project,
                    threadId: thread,
                    limit: limit,
                    runLimit: runLimit,
                    beforePosition: beforePosition
                )
            },
            fetchFullText: { message, threadId, projectId, runId in
                try await self.fullText(of: message, threadId: threadId, projectId: projectId, runId: runId)
            }
        )
    }

    static func decodeRoutineHistory(_ value: Any, routine: T3ScheduledRoutine) throws -> [T3RoutineRun] {
        guard let project = routine.projectId, let thread = routine.boundThreadId else {
            throw T3MCPError.invalidResponse("Could not verify the routine’s thread history.")
        }
        let page = try RoutineHistoryReader.decodeVerifiedPage(value, projectId: project, threadId: thread)
        return page.runs(scheduleID: routine.id)
    }
}
