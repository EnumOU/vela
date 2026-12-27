import Foundation

public struct T3RunKey: Hashable, Identifiable, Sendable {
    public let serverID: UUID
    public let projectId: String
    public let threadId: String
    public let runId: String
    public var id: Self { self }

    public init(serverID: UUID, projectId: String, threadId: String, runId: String) {
        self.serverID = serverID
        self.projectId = projectId
        self.threadId = threadId
        self.runId = runId
    }
}

public struct T3RunProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case accepted, running, awaitingInput, interrupted, failed, complete, replied, unknown
    }

    public let key: T3RunKey
    public private(set) var phase: Phase = .accepted
    public private(set) var isStale = false
    public private(set) var pendingQuestionRequestIds: [String] = []
    public private(set) var pendingRequestCount: Int?
    public private(set) var pendingWorkCount: Int?
    public var isTerminal: Bool {
        phase == .complete || phase == .failed || phase == .interrupted || phase == .replied
    }

    public init(key: T3RunKey) {
        self.key = key
    }

    /// A later turn owns the thread's pending counts. A historical reply is
    /// evidence of an answer, without asserting that all background work ended.
    public mutating func observeHistoricalReply() {
        guard !isTerminal else { return }
        isStale = false
        pendingQuestionRequestIds = []
        pendingRequestCount = nil
        pendingWorkCount = nil
        phase = .replied
    }

    public mutating func disconnected() {
        if !isTerminal { isStale = true }
    }

    public mutating func update(
        status: String?,
        pendingQuestionRequestIds: [String],
        pendingRequestCount: Int?,
        pendingWorkCount: Int?
    ) {
        // A delayed receipt cannot supersede a later observation of this run.
        guard !isTerminal else { return }
        let status = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let receipt = ["accepted", "queued", "starting", "pending"].contains(status ?? "")
        guard !receipt || phase == .accepted else { return }

        isStale = false
        self.pendingQuestionRequestIds = pendingQuestionRequestIds
        self.pendingRequestCount = pendingRequestCount
        self.pendingWorkCount = pendingWorkCount

        switch status {
        case "failed", "error":
            phase = .failed
        case "interrupted", "cancelled", "canceled", "rolled_back":
            phase = .interrupted
        case "waiting", "awaiting_input", "awaitinginput", "waiting_for_input":
            phase = .awaitingInput
        default:
            if !pendingQuestionRequestIds.isEmpty || (pendingRequestCount ?? 0) > 0 {
                phase = .awaitingInput
            } else if (pendingWorkCount ?? 0) > 0 || status == "running" || status == "in_progress" {
                phase = .running
            } else if status == "completed" || status == "complete" {
                // Both counts must be present in the same completion snapshot.
                phase = pendingRequestCount == 0 && pendingWorkCount == 0 ? .complete : .unknown
            } else {
                phase = receipt ? .accepted : .unknown
            }
        }
    }
}

public struct ThreadUpdateAnnouncement: Equatable, Sendable {
    public let watched: WatchedThread
    public let spokenSummary: String
    public let isDoneWatching: Bool

    public init(watched: WatchedThread, spokenSummary: String, isDoneWatching: Bool) {
        self.watched = watched
        self.spokenSummary = spokenSummary
        self.isDoneWatching = isDoneWatching
    }
}

/// Evaluates a refreshed `T3ThreadDetail` against a `WatchedThread` to detect
/// when an asynchronous agent turn has genuinely finished and produced a new reply.
public enum ThreadWatcherEvaluator {
    public static func evaluate(
        watched: WatchedThread,
        detail: T3ThreadDetail,
        language: VoiceLanguage,
        includeContextPrefix: Bool = false
    ) -> ThreadUpdateAnnouncement? {
        guard watched.threadId == detail.threadId else { return nil }
        // The thread status describes only the newest run.
        if let expected = watched.expectedRunId, detail.latestRunId != expected { return nil }
        // A reduced response may omit project or run identity. Even in that
        // case never turn a known pending request or background job into success.
        if ["idle", "completed"].contains(detail.status?.lowercased() ?? "") {
            guard detail.activeRunId == nil, detail.pendingQuestionRequestIds?.isEmpty != false,
                  detail.pendingWorkCount == nil || detail.pendingWorkCount == 0,
                  detail.pendingRequestCount == nil || detail.pendingRequestCount == 0 else { return nil }
        }
        return announcement(watched: watched, detail: detail, language: language,
                            includeContextPrefix: includeContextPrefix,
                            status: detail.status, currentRun: detail.latestRunId)
    }

    public static func evaluate(
        watched: WatchedThread,
        detail: T3ThreadDetail,
        language: VoiceLanguage,
        includeContextPrefix: Bool = false,
        progress: T3RunProgress
    ) -> ThreadUpdateAnnouncement? {
        let key = progress.key
        guard !progress.isStale, key.serverID == watched.instanceId,
              key.threadId == watched.threadId, key.threadId == detail.threadId,
              detail.projectId == nil || detail.projectId == key.projectId,
              key.runId == (watched.expectedRunId ?? detail.latestRunId) else { return nil }

        let status: String
        switch progress.phase {
        case .complete: status = "completed"
        case .replied:
            guard detail.messages.contains(where: { $0.isAssistant && $0.runId == key.runId }) else { return nil }
            status = "completed"
        case .failed: status = "failed"
        case .interrupted: status = "interrupted"
        case .awaitingInput: status = "waiting"
        case .accepted, .running, .unknown: return nil
        }
        return announcement(watched: watched, detail: detail, language: language,
                            includeContextPrefix: includeContextPrefix,
                            status: status, currentRun: key.runId, scoped: true)
    }

    private static func announcement(
        watched: WatchedThread, detail: T3ThreadDetail, language: VoiceLanguage,
        includeContextPrefix: Bool, status rawStatus: String?, currentRun: String?, scoped: Bool = false
    ) -> ThreadUpdateAnnouncement? {
        let status = rawStatus?.lowercased() ?? "unknown"
        let stopped = ["failed", "cancelled", "interrupted", "rolled_back"].contains(status)
        guard stopped || ["completed", "waiting", "idle"].contains(status) else { return nil }

        let latestAssistant: T3ThreadMessage?
        if scoped || watched.expectedRunId != nil {
            latestAssistant = detail.messages.last { $0.isAssistant && $0.runId == currentRun }
        } else {
            latestAssistant = detail.messages.reversed().prefix { !$0.role.lowercased().contains("user") }
                .first { item in
                    guard item.isAssistant else { return false }
                    if let run = item.runId, let currentRun { return run == currentRun }
                    return true
                }
        }
        let latestItemId = latestAssistant?.itemId
        let latestAssistantText = latestAssistant?.text
        let newItem = latestItemId != nil && latestItemId != watched.lastAnnouncedItemId
        let newText = latestAssistantText != nil && latestAssistantText != watched.lastAnnouncedAssistantText
        // A messages-only host can deliver a new reply without confirming completion.
        if !scoped && !stopped && status != "waiting" && !newItem && !newText { return nil }
        let changedRun = currentRun != nil && watched.baselineRunId != nil && currentRun != watched.baselineRunId
        let matchedRun = scoped || (watched.expectedRunId != nil && currentRun == watched.expectedRunId)
        let firstTerminal = watched.baselineRunId == nil && watched.lastAnnouncedItemId == nil
            && watched.lastAnnouncedAssistantText == nil && (stopped || status == "waiting")
        guard newItem || newText || changedRun || matchedRun || firstTerminal else { return nil }
        guard watched.awaitingNewReply || watched.lastKnownStatus?.lowercased() != status || newItem || newText else {
            return nil
        }

        var updated = watched
        if let title = detail.title, !title.isEmpty {
            updated.title = title
        }
        updated.lastKnownStatus = rawStatus
        updated.lastAnnouncedMessageCount = detail.messages.count
        if let latestItemId {
            updated.lastAnnouncedItemId = latestItemId
        }
        if let latestAssistantText {
            updated.lastAnnouncedAssistantText = latestAssistantText
        }
        if let currentRun {
            updated.baselineRunId = currentRun
        }
        updated.awaitingNewReply = false

        let replySnippet = (newItem || newText ? latestAssistantText : nil)
            .map { SpeechTextCleaner.cleanForSpeech($0, maxChars: 650, language: language) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let contextPrefix: String
        if includeContextPrefix {
            contextPrefix = "\(updated.title) · \(updated.instanceName). "
        } else {
            contextPrefix = ""
        }

        let spoken: String
        switch status {
        case "failed":
            if let replySnippet {
                spoken = contextPrefix + CoreL10n.string("That failed. \(replySnippet)", language: language)
            } else {
                spoken = contextPrefix + CoreL10n.string("That task failed.", language: language)
            }

        case "waiting":
            if let replySnippet {
                spoken = "\(contextPrefix)\(replySnippet)"
            } else {
                spoken = contextPrefix + CoreL10n.string("The agent is waiting for your input.", language: language)
            }

        case "interrupted", "cancelled", "rolled_back":
            spoken = contextPrefix + CoreL10n.string("The task was stopped.", language: language)

        default:
            if let replySnippet {
                spoken = "\(contextPrefix)\(replySnippet)"
            } else {
                spoken = contextPrefix + CoreL10n.string("Done.", language: language)
            }
        }

        return ThreadUpdateAnnouncement(
            watched: updated,
            spokenSummary: spoken,
            isDoneWatching: status != "waiting"
        )
    }
}
