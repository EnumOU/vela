import Foundation
import VelaCore

struct RunState {
    var progress: T3RunProgress
    var activity: T3RunActivity?
    var request: String?
    var busy = false
    var notice: String?
    var question: T3PendingQuestion?
    var canSteer: Bool?
    var canInterrupt: Bool?
    var lastOutcome: T3RunOutcome?
    var refreshID: UUID?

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
        guard let project = detail.projectId, !project.isEmpty else { return }
        let visible = connection.activeInstance == instance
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
        runStates[key]?.busy = true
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
            runStates[key]?.question = nil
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
        runStates[key]?.busy = false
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
              state.progress.pendingQuestionRequestIds.contains(requestID) else { return }
        let epoch = connection.workspaceEpoch
        runStates[key]?.busy = true
        defer { if epoch == connection.workspaceEpoch { runStates[key]?.busy = false } }
        do {
            let question = try await connection.mcpClient(for: instance).pendingQuestion(
                threadId: key.threadId, projectId: key.projectId, runId: key.runId, requestId: requestID)
            guard epoch == connection.workspaceEpoch, runStates[key]?.progress.pendingQuestionRequestIds.contains(requestID) == true else { return }
            runStates[key]?.question = question
            runStates[key]?.notice = nil
        } catch {
            guard epoch == connection.workspaceEpoch else { return }
            runStates[key]?.notice = L10n.string("Couldn’t verify this question. Review it in T3 Code.", language: connection.settings.language)
        }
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
