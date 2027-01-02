import Foundation
import VelaCore

struct RunState {
    var progress: T3RunProgress
    var activity: T3RunActivity?
    var request: String?
    var operating = false
    var busy: Bool { operating || loadingQuestionID != nil }
    var notice: String?
    var question: T3PendingQuestion?
    var loadingQuestionID: String?
    // A receipt can arrive before the list or activity timeline has caught up.
    var submittedQuestionID: String?
    var unconfirmedQuestionID: String?
    var canSteer: Bool?
    var canInterrupt: Bool?
    var lastOutcome: T3RunOutcome?
    var refreshID: UUID?

    var showsReplyActivity: Bool {
        if activity?.items.isEmpty == false || !approvals.isEmpty { return true }
        switch progress.phase {
        case .running, .awaitingInput, .failed, .interrupted: return true
        case .accepted, .unknown, .complete, .replied: return false
        }
    }

    var approvals: [T3ActivityItem] {
        guard progress.phase == .awaitingInput, !progress.isStale,
              (progress.pendingRequestCount ?? 0) > progress.pendingQuestionRequestIds.count else { return [] }
        return activity?.pendingApprovals ?? []
    }

    init(key: T3RunKey) { progress = T3RunProgress(key: key) }

    mutating func update(status: String?, questions: [String], requests: Int?, work: Int?) {
        progress.update(status: status, pendingQuestionRequestIds: questions,
                        pendingRequestCount: requests, pendingWorkCount: work)
        if let question, !questions.contains(question.requestId) { self.question = nil }
    }
}

/// A list badge alone cannot identify a question. Only a current run with a single
/// outstanding question can offer an answer without opening Activity.
struct DaybookRequest: Equatable {
    let key: T3RunKey
    let requestID: String

    init?(_ detail: T3ThreadDetail, serverID: UUID) {
        guard let project = detail.projectId, !project.isEmpty,
              let run = detail.activeRunId, !run.isEmpty,
              detail.latestRunId == nil || detail.latestRunId == run,
              Self.canAnswer(status: detail.runStatuses?[run] ?? detail.status),
              detail.pendingRequestCount == nil || detail.pendingRequestCount == 1,
              let ids = detail.pendingQuestionRequestIds, ids.count == 1, !ids[0].isEmpty,
              detail.settled != true, detail.archived != true else { return nil }
        key = T3RunKey(serverID: serverID, projectId: project, threadId: detail.threadId, runId: run)
        requestID = ids[0]
    }

    private static func canAnswer(status: String?) -> Bool {
        guard let status else { return true }
        return ["running", "in_progress", "waiting", "awaiting_input", "awaitinginput", "waiting_for_input"]
            .contains(status.lowercased())
    }

    func matches(_ thread: T3ThreadSummary) -> Bool {
        thread.id == key.threadId && thread.projectId == key.projectId &&
            (thread.latestRunId == nil || thread.latestRunId == key.runId) &&
            (thread.pendingRequestCount == nil || thread.pendingRequestCount == 1) &&
            thread.needsAction && Self.canAnswer(status: thread.status) && !thread.archived
    }
}

extension T3PendingQuestion {
    var daybookPrompt: Prompt? {
        guard prompts.count == 1, let prompt = prompts.first, (1...3).contains(prompt.options.count),
              prompt.text.count <= 200, prompt.options.allSatisfy({ $0.count <= 60 }),
              prompt.optionDescriptions.allSatisfy({ $0.count <= 100 }) else { return nil }
        return prompt
    }
}

// T3 can replace one pending approval with another without changing the count.
struct PendingReview: Equatable {
    let key: T3RunKey
    let itemCount: Int?
    let requestCount: Int
    let questions: [String]
}

extension ChatStore {
    var pendingReview: PendingReview? {
        guard let detail = activeChatDetail, detail.threadId == activeChatThreadId,
              let key = runKey(for: detail.activeRunId, detail: detail),
              let count = detail.pendingRequestCount,
              count > (detail.pendingQuestionRequestIds ?? []).count else { return nil }
        return PendingReview(key: key, itemCount: detail.itemCount, requestCount: count,
                             questions: detail.pendingQuestionRequestIds ?? [])
    }

    func previewPendingReview(_ review: PendingReview) async {
        let key = review.key
        guard let instance = connection.activeInstance, instance.id == key.serverID,
              activeActivityRunKey != key, pendingReview == review else { return }
        let epoch = connection.workspaceEpoch
        let refreshID = runStates[key]?.refreshID
        let activity = try? await connection.mcpClient(for: instance).readActivity(
            threadId: key.threadId, projectId: key.projectId, runId: key.runId, latestOnly: true)
        guard !Task.isCancelled, epoch == connection.workspaceEpoch, pendingReview == review,
              runStates[key]?.refreshID == refreshID else { return }
        runStates[key]?.activity = activity
    }

    func runKey(for run: String?, detail: T3ThreadDetail) -> T3RunKey? {
        guard let id = connection.activeInstance?.id, let run, !run.isEmpty, let project = detail.projectId,
              !project.isEmpty else { return nil }
        return T3RunKey(serverID: id, projectId: project, threadId: detail.threadId, runId: run)
    }

    /// The lightweight message read also carries the thread's current run metadata.
    /// Chat previews the newest steps only when a request is missing from the question list.
    func trackRuns(_ detail: T3ThreadDetail, on instance: T3InstanceConfig, historical: Bool = false) {
        let visible = connection.activeInstance == instance
        if visible, !historical {
            daybookRequests[detail.threadId] = DaybookRequest(detail, serverID: instance.id)
        }
        guard let project = detail.projectId, !project.isEmpty else { return }
        let current = detail.activeRunId ?? detail.latestRunId
        let requests = detail.messages.filter { !$0.isAssistant }
        var ids = Set(requests.compactMap(\.runId))
        if let current { ids.insert(current) }
        for watched in watchedThreads where watched.instanceId == instance.id && watched.threadId == detail.threadId {
            if let run = watched.expectedRunId { ids.insert(run) }
        }
        var changes = runStates
        for id in ids {
            guard !id.isEmpty else { continue }
            let key = T3RunKey(serverID: instance.id, projectId: project, threadId: detail.threadId, runId: id)
            var state = changes[key] ?? RunState(key: key)
            if visible, let message = requests.first(where: { $0.runId == id }) {
                state.request = message.text
            }
            if !historical || changes[key] == nil {
                let latest = current == id
                let status = detail.runStatuses?[id] ?? (latest ? detail.status : nil)
                if !latest, current != nil, status == "completed",
                   detail.messages.contains(where: { $0.isAssistant && $0.runId == id }) {
                    state.progress.observeHistoricalReply()
                } else if latest || status != nil {
                    state.update(status: status, questions: latest ? detail.pendingQuestionRequestIds ?? [] : [],
                                 requests: latest ? detail.pendingRequestCount : nil,
                                 work: latest ? detail.pendingWorkCount : nil)
                }
            }
            changes[key] = state
        }
        runStates = changes
    }

    func refreshRun(_ key: T3RunKey) async {
        guard let instance = connection.activeInstance, instance.id == key.serverID,
              runStates[key] != nil else { return }
        let epoch = connection.workspaceEpoch
        let id = UUID()
        runStates[key]?.refreshID = id
        do {
            let client = connection.mcpClient(for: instance)
            var activity = try await client.readActivity(
                threadId: key.threadId, projectId: key.projectId, runId: key.runId,
                includePreviews: activeActivityRunKey == key)
            guard epoch == connection.workspaceEpoch, !Task.isCancelled,
                  var state = runStates[key], state.refreshID == id else { return }
            if activeActivityRunKey != key { activity.clearStepPreviews() }
            state.activity = activity
            if activity.runStatus != nil || activity.activeRunId == key.runId {
                state.update(status: activity.runStatus, questions: activity.pendingQuestionRequestIds,
                             requests: activity.pendingRequestCount, work: activity.pendingWorkCount)
            }
            runStates[key] = state
            if !state.progress.isTerminal, state.canSteer == nil {
                let capabilities = try? await client.runControlSupport()
                guard epoch == connection.workspaceEpoch, runStates[key]?.refreshID == id else { return }
                runStates[key]?.canSteer = capabilities?.steer
                runStates[key]?.canInterrupt = capabilities?.interrupt
            }
        } catch {
            guard epoch == connection.workspaceEpoch, runStates[key]?.refreshID == id, !Task.isCancelled else { return }
            runStates[key]?.progress.disconnected()
        }
    }

    private func operate(_ key: T3RunKey, _ action: (T3MCPClient) async throws -> T3RunOutcome) async {
        guard let instance = connection.activeInstance, instance.id == key.serverID,
              let state = runStates[key], !state.busy else { return }
        let lang = connection.settings.language
        guard !state.progress.isStale, !state.progress.isTerminal else {
            runStates[key]?.notice = L10n.string("Refresh the request status.", language: lang)
            return
        }
        let epoch = connection.workspaceEpoch
        runStates[key]?.operating = true
        runStates[key]?.notice = nil
        let outcome: T3RunOutcome
        do { outcome = try await action(connection.mcpClient(for: instance)) }
        catch { outcome = .unconfirmed }
        guard epoch == connection.workspaceEpoch, runStates[key] != nil else { return }
        let notice: String
        switch outcome {
        case .interruptRequested:
            notice = L10n.string("Stop requested. Waiting for confirmation.", language: lang)
        case .stopped:
            runStates[key]?.update(status: "interrupted", questions: [], requests: nil, work: nil)
            notice = L10n.string("Stopped. Earlier changes remain.", language: lang)
        case .steered:
            notice = L10n.string("Instruction delivered to this run.", language: lang)
        case .queued:
            notice = L10n.string("Instruction queued for a later turn.", language: lang)
        case .answered:
            notice = L10n.string("Answer submitted.", language: lang)
            runStates[key]?.submittedQuestionID = state.question?.requestId
            if runStates[key]?.question == state.question { runStates[key]?.question = nil }
        case .unsupported:
            notice = L10n.string("This host can’t target this run safely. Continue in T3 Code.", language: lang)
        case .stale:
            notice = L10n.string("That run is no longer active.", language: lang)
        case .unconfirmed:
            notice = L10n.string("Outcome unconfirmed. Check T3 Code before trying again.", language: lang)
        case .rejected:
            notice = L10n.string("The host rejected this action.", language: lang)
        }
        runStates[key]?.notice = notice
        runStates[key]?.lastOutcome = outcome
        await refreshRun(key)
        guard epoch == connection.workspaceEpoch else { return }
        runStates[key]?.operating = false
    }

    func control(_ key: T3RunKey, action: T3RunAction) async {
        await operate(key) { client in
            try await client.controlRun(threadId: key.threadId, projectId: key.projectId,
                                        runId: key.runId, action: action, clientRequestId: UUID().uuidString)
        }
    }

    func loadQuestion(_ key: T3RunKey, requestID: String) async {
        guard let instance = connection.activeInstance, instance.id == key.serverID,
              let state = runStates[key], !state.busy, !state.progress.isStale,
              !state.progress.isTerminal, state.submittedQuestionID != requestID,
              state.progress.pendingQuestionRequestIds.contains(requestID) else { return }
        let epoch = connection.workspaceEpoch
        runStates[key]?.loadingQuestionID = requestID
        defer { if epoch == connection.workspaceEpoch { runStates[key]?.loadingQuestionID = nil } }
        do {
            let question = try await connection.mcpClient(for: instance).pendingQuestion(
                threadId: key.threadId, projectId: key.projectId, runId: key.runId, requestId: requestID)
            guard !Task.isCancelled, epoch == connection.workspaceEpoch,
                  runStates[key]?.progress.pendingQuestionRequestIds.contains(requestID) == true else { return }
            runStates[key]?.question = question
            runStates[key]?.notice = nil
        } catch {
            guard !Task.isCancelled, epoch == connection.workspaceEpoch,
                  runStates[key]?.progress.pendingQuestionRequestIds.contains(requestID) == true else { return }
            runStates[key]?.notice = L10n.string("Couldn’t verify this question. Review it in T3 Code.", language: connection.settings.language)
        }
    }

    func daybookRequest(for thread: T3ThreadSummary) -> DaybookRequest? {
        guard let request = daybookRequests[thread.id], request.matches(thread),
              connection.activeInstanceId == request.key.serverID, connection.isActiveInstanceConnected,
              connection.assistantProjectId == request.key.projectId, workspaceError == nil,
              let state = runStates[request.key], state.submittedQuestionID != request.requestID,
              state.progress.phase == .awaitingInput, !state.progress.isStale,
              state.progress.pendingQuestionRequestIds == [request.requestID],
              state.progress.pendingRequestCount == nil || state.progress.pendingRequestCount == 1
        else { return nil }
        return request
    }

    func answerFromDaybook(_ request: DaybookRequest, question: T3PendingQuestion, option: String) async {
        let key = request.key
        func isCurrent() -> Bool {
            guard let thread = assistantThreads.first(where: { $0.id == key.threadId }) else { return false }
            return daybookRequest(for: thread) == request && runStates[key]?.question == question
        }
        guard isCurrent(), runStates[key]?.busy == false, question.requestId == request.requestID,
              runStates[key]?.unconfirmedQuestionID != request.requestID,
              question.threadId == key.threadId, question.runId == key.runId, question.projectId == key.projectId,
              let prompt = question.daybookPrompt, prompt.options.contains(option) else { return }
        let epoch = connection.workspaceEpoch
        await operate(key) { client in
            // Recheck the identities and the exact options the user saw. Activity and
            // the feed use the same busy flag, receipt checks and run refresh.
            guard let live = try? await client.readPage(threadId: key.threadId, limit: 1,
                                                        verifyingProjectId: key.projectId),
                  epoch == connection.workspaceEpoch, isCurrent(),
                  DaybookRequest(live, serverID: key.serverID) == request,
                  let current = try? await client.pendingQuestion(threadId: key.threadId, projectId: key.projectId,
                                                                  runId: key.runId, requestId: request.requestID),
                  epoch == connection.workspaceEpoch, isCurrent() else { return .stale }
            guard current == question else {
                runStates[key]?.question = current
                return .stale
            }
            try await client.respondToQuestion(question, answers: [prompt.id: option])
            return .answered
        }
        guard epoch == connection.workspaceEpoch else { return }
        switch runStates[key]?.lastOutcome {
        case .answered:
            runControlFeedback = nil
            daybookConfirmation = L10n.string("Answered · \(option)", language: connection.settings.language)
        case .stale:
            if runStates[key]?.question == question { runStates[key]?.question = nil }
            let notice = L10n.string("This question may have changed. Check it before answering.",
                                     language: connection.settings.language)
            runStates[key]?.notice = notice
            runControlFeedback = notice
        default:
            // Don't offer a second one-tap send if the host may have received the first.
            if runStates[key]?.lastOutcome == .unconfirmed { runStates[key]?.unconfirmedQuestionID = request.requestID }
            runControlFeedback = runStates[key]?.notice
        }
        await onRefreshWorkspace?(true)
    }

    func answer(_ key: T3RunKey, question: T3PendingQuestion, answers: [String: String]) async {
        guard runStates[key]?.question == question, question.threadId == key.threadId,
              question.runId == key.runId, question.projectId == key.projectId else { return }
        await operate(key) { client in
            try await client.respondToQuestion(question, answers: answers)
            return .answered
        }
    }
}
