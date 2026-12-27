import Foundation
import Observation
import VelaCore

/// Manages scheduled routines inventory, CRUD operations, run history,
/// and staging routine follow-up prompts into Chat.
@MainActor
@Observable
public final class RoutinesStore {
    public var routines: [T3ScheduledRoutine] = []
    public var routinesError: String?
    var busyRoutines = Set<String>()
    private(set) var routineFeedback: [String: String] = [:]

    static let routinesTTL: TimeInterval = 120

    @ObservationIgnored private let connection: ConnectionStore
    private var routineSyncID: UUID?
    var isRefreshingRoutines: Bool { routineSyncID != nil }
    private var routineOutputThreads: [UUID: Set<String>] = [:]
    @ObservationIgnored private var routinesFetchedAt: [UUID: Date] = [:]
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var onStageDraft: ((String, T3InstanceConfig) throws -> Void)?
    @ObservationIgnored var onRefreshTabEntry: (() async -> Void)?
    @ObservationIgnored var onRefreshManual: (() async -> Void)?
    @ObservationIgnored var onLoadRoutineRuns: ((T3ScheduledRoutine) async throws -> [T3RoutineRun])?

    init(connection: ConnectionStore) {
        self.connection = connection
    }

    func isOutputThread(_ threadId: String, on instanceId: UUID) -> Bool {
        routineOutputThreads[instanceId]?.contains(threadId) == true
    }

    func clearState(for instanceId: UUID) {
        routineOutputThreads[instanceId] = nil
        routinesFetchedAt[instanceId] = nil
    }

    func resetForActivation() {
        routineSyncID = nil
        routines = []
        routineFeedback = [:]
        busyRoutines = []
        routinesError = nil
    }

    func resetAll() {
        routineOutputThreads.removeAll()
        routinesFetchedAt.removeAll()
        resetForActivation()
    }

    public func refreshRoutines(force: Bool = true) async {
        guard let instance = connection.activeInstance, connection.isInstanceAuthorized(instance) else { return }
        if !force, let fetchedAt = routinesFetchedAt[instance.id],
           now().timeIntervalSince(fetchedAt) < Self.routinesTTL {
            return
        }
        let request = UUID()
        routineSyncID = request
        let client = connection.mcpClient(for: instance)
        func current() -> Bool { request == routineSyncID }
        defer { if current() { routineSyncID = nil } }
        do {
            // An omitted project asks MCP for its own default workspace, which may be unrelated.
            guard let project = try await connection.resolveAssistantProjectId(for: instance, client: client) else {
                throw T3MCPError.invalidResponse(L10n.string(
                    "Select an existing workspace to manage routines.",
                    language: connection.settings.language
                ))
            }
            guard current() else { return }
            let fetched = try await client.listScheduledTasks(projectId: project)
            guard current() else { return }
            connection.assistantProjectId = project
            routines = fetched
            routineOutputThreads[instance.id] = Set(fetched.compactMap(\.boundThreadId))
            routinesFetchedAt[instance.id] = now()
            routinesError = nil
        } catch {
            guard current() else { return }
            routinesError = error.localizedDescription
        }
    }

    @discardableResult
    public func createRoutine(title: String, prompt: String, schedule: T3RoutineSchedule,
                              enabled: Bool = false) async throws -> T3ScheduledRoutine {
        guard let instance = connection.activeInstance else { throw T3OAuthError.notAuthorized }
        let client = connection.mcpClient(for: instance)
        let epoch = connection.workspaceEpoch
        guard let project = try await connection.resolveAssistantProjectId(for: instance, client: client),
              epoch == connection.workspaceEpoch else {
            throw T3MCPError.invalidResponse(L10n.string(
                "Select an existing workspace to create a routine.",
                language: connection.settings.language
            ))
        }
        struct Created: Decodable {
            let scheduledTaskId: String?
            let id: String?
        }
        let receipt = try await client.upsertScheduledTask(projectId: project, title: title, prompt: prompt,
                                                           schedule: schedule, enabled: enabled)
        guard epoch == connection.workspaceEpoch else { throw CancellationError() }
        await refreshRoutines()
        guard epoch == connection.workspaceEpoch else { throw CancellationError() }
        let created = try? JSONDecoder().decode(Created.self, from: Data(receipt.utf8))
        let createdId = created?.scheduledTaskId ?? created?.id
        if let createdId, var row = routines.first(where: { $0.id == createdId }) {
            if row.prompt == nil { row.prompt = prompt }
            return row
        }
        return T3ScheduledRoutine(
            id: createdId ?? UUID().uuidString, title: title, prompt: prompt, enabled: enabled,
            schedule: schedule, projectId: project
        )
    }

    /// Same-name schedules are choices for the user, never implicit update targets.
    func matchingRoutines(title: String) -> [T3ScheduledRoutine] {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let project = connection.assistantProjectId else { return [] }
        return routines.filter {
            $0.projectId == project && $0.title.trimmingCharacters(in: .whitespacesAndNewlines)
                .localizedCaseInsensitiveCompare(name) == .orderedSame
        }
    }

    func currentRoutine(_ routine: T3ScheduledRoutine) -> T3ScheduledRoutine? {
        guard let project = connection.assistantProjectId, routine.projectId == project else { return nil }
        return routines.first { $0.id == routine.id && $0.projectId == project }
    }

    func routineDetails(_ routine: T3ScheduledRoutine) async throws -> T3ScheduledRoutine {
        guard let instance = connection.activeInstance, let initial = currentRoutine(routine),
              initial.boundThreadId == routine.boundThreadId else { throw CancellationError() }
        let epoch = connection.workspaceEpoch
        let full = try await connection.mcpClient(for: instance).scheduledTask(id: routine.id, projectId: routine.projectId)
        guard epoch == connection.workspaceEpoch, !Task.isCancelled,
              let current = currentRoutine(routine), current.boundThreadId == initial.boundThreadId,
              initial.boundThreadId == full.boundThreadId else {
            throw CancellationError()
        }
        return full
    }

    public func refreshForTabEntry() async {
        if let onRefreshTabEntry {
            await onRefreshTabEntry()
        } else {
            await refreshRoutines(force: true)
        }
    }

    public func refreshManually() async {
        if let onRefreshManual {
            await onRefreshManual()
        } else {
            await refreshRoutines(force: true)
        }
    }

    func routineRuns(_ routine: T3ScheduledRoutine) async throws -> [T3RoutineRun] {
        guard let instance = connection.activeInstance, let current = currentRoutine(routine),
              current.boundThreadId == routine.boundThreadId else { throw CancellationError() }
        let epoch = connection.workspaceEpoch
        let runs: [T3RoutineRun]
        if let onLoadRoutineRuns {
            runs = try await onLoadRoutineRuns(current)
        } else {
            runs = try await connection.mcpClient(for: instance).recentRoutineRuns(for: current)
        }
        guard epoch == connection.workspaceEpoch, !Task.isCancelled,
              let latest = currentRoutine(routine), latest.boundThreadId == current.boundThreadId else { throw CancellationError() }
        return runs
    }

    private enum RoutineChange {
        case edit(title: String?, prompt: String?, schedule: T3RoutineSchedule?)
        case enable(Bool)
        case delete
        case run
    }

    /// Keep the row busy until a fresh inventory confirms the effect. A transport
    /// failure can leave the outcome unknown, so never replay a write here.
    private func changeRoutine(_ routine: T3ScheduledRoutine, _ change: RoutineChange) async throws {
        guard let instance = connection.activeInstance, connection.isInstanceAuthorized(instance),
              let current = currentRoutine(routine), current.boundThreadId == routine.boundThreadId,
              let project = current.projectId,
              routinesError == nil else {
            throw T3MCPError.invalidResponse(L10n.string(
                "Refresh the routine before making changes.",
                language: connection.settings.language
            ))
        }
        let id = current.id
        guard busyRoutines.insert(id).inserted else {
            throw T3MCPError.toolError(L10n.string(
                "Waiting for the previous routine change.",
                language: connection.settings.language
            ))
        }
        let epoch = connection.workspaceEpoch
        defer { if epoch == connection.workspaceEpoch { busyRoutines.remove(id) } }
        let client = connection.mcpClient(for: instance)
        routineFeedback[id] = nil
        func ensureCurrent() throws {
            guard epoch == connection.workspaceEpoch else { throw CancellationError() }
        }

        do {
            switch change {
            case let .edit(title, prompt, schedule):
                _ = try await client.upsertScheduledTask(scheduledTaskId: id, projectId: project, title: title,
                                                         prompt: prompt, schedule: schedule)
            case let .enable(enabled):
                guard current.enabledState == !enabled, !enabled || current.blockedByPolicy == nil else {
                    throw T3MCPError.toolError(L10n.string(
                        "This routine changed or is blocked. Refresh before resuming.",
                        language: connection.settings.language
                    ))
                }
                _ = try await client.upsertScheduledTask(scheduledTaskId: id, projectId: project, enabled: enabled)
            case .delete:
                _ = try await client.deleteScheduledTask(scheduledTaskId: id)
            case .run:
                guard current.blockedByPolicy == nil, current.lastRunStatus != "running" else {
                    throw T3MCPError.toolError(L10n.string(
                        "This routine is blocked or already running.",
                        language: connection.settings.language
                    ))
                }
                _ = try await client.runScheduledTaskNow(scheduledTaskId: id)
                try ensureCurrent()
                routineFeedback[id] = L10n.string(
                    "The scheduler started a run. Refresh to check the outcome.",
                    language: connection.settings.language
                )
            }
        } catch {
            try ensureCurrent()
            await refreshRoutines()
            try ensureCurrent()
            throw error
        }
        try ensureCurrent()
        await refreshRoutines()
        try ensureCurrent()
        // The schedule tool accepts a clock time and the host supplies the zone.
        if case .edit(_, _, let schedule) = change, schedule?.type == .fixedTime,
           current.schedule.type == .fixedTime, let zone = current.timeZone,
           let saved = currentRoutine(current), saved.timeZone != zone {
            routineFeedback[id] = L10n.string(
                "The server didn’t confirm the original time zone. Check the trigger and next run.",
                language: connection.settings.language
            )
        }
        if case .enable(false) = change, currentRoutine(current)?.lastRunStatus == "running" {
            routineFeedback[id] = L10n.string(
                "Paused. The current run is still active.",
                language: connection.settings.language
            )
        }
    }

    func updateRoutine(_ routine: T3ScheduledRoutine, title: String?, prompt: String?,
                       schedule: T3RoutineSchedule?) async throws {
        guard title != nil || prompt != nil || schedule != nil else { return }
        try await changeRoutine(routine, .edit(title: title, prompt: prompt, schedule: schedule))
    }

    @discardableResult
    func saveRoutineDraft(_ draft: RoutineEditorDraft) async throws -> T3ScheduledRoutine? {
        guard draft.canSaveContent else { return nil }
        if let existing = draft.existing {
            guard let payload = draft.updatePayload else { return nil }
            try await updateRoutine(
                existing,
                title: payload.title,
                prompt: payload.prompt,
                schedule: payload.schedule
            )
            return currentRoutine(existing)
        }
        return try await createRoutine(
            title: draft.trimmedTitle,
            prompt: draft.decoratedPrompt,
            schedule: draft.currentSchedule,
            enabled: false
        )
    }

    private func perform(_ change: RoutineChange, on routine: T3ScheduledRoutine) async {
        guard !busyRoutines.contains(routine.id) else { return }
        let epoch = connection.workspaceEpoch
        do {
            try await changeRoutine(routine, change)
        } catch is CancellationError {
            return
        } catch {
            guard epoch == connection.workspaceEpoch else { return }
            let explanation = error.localizedDescription
            if case .run = change {
                routineFeedback[routine.id] = L10n.string(
                    "Run Now needs scheduler access on the host. \(explanation)",
                    language: connection.settings.language
                )
            } else {
                routineFeedback[routine.id] = explanation
            }
        }
    }

    public func toggleRoutine(_ routine: T3ScheduledRoutine) async {
        guard let enabled = routine.enabledState else { return }
        await perform(.enable(!enabled), on: routine)
    }

    public func deleteRoutine(_ routine: T3ScheduledRoutine) async { await perform(.delete, on: routine) }
    public func runRoutineNow(_ routine: T3ScheduledRoutine) async { await perform(.run, on: routine) }

    /// Stage an ordinary chat draft. It is never a substitute for a scheduler run.
    func prepareRoutineChat(_ routine: T3ScheduledRoutine) throws {
        guard let server = connection.activeInstance, routine.projectId == connection.assistantProjectId,
              let current = currentRoutine(routine), current.boundThreadId == routine.boundThreadId,
              let rawPrompt = routine.prompt else {
            throw T3MCPError.invalidResponse(L10n.string(
                "This prompt is unavailable for Chat.",
                language: connection.settings.language
            ))
        }
        let prompt = RoutineTaskPromptContract.strip(rawPrompt)
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw T3MCPError.invalidResponse(L10n.string(
                "This prompt is unavailable for Chat.",
                language: connection.settings.language
            ))
        }
        try onStageDraft?(prompt, server)
    }
}

struct RoutineTemplate: Equatable, Identifiable {
    enum Kind: String, CaseIterable {
        case morningBrief
        case actionReview
        case weeklyReview
    }

    let kind: Kind
    let title: String
    let prompt: String
    let hour: Int
    let minute: Int
    let days: Set<Int>
    let createsActionableTasks: Bool

    var id: Kind { kind }

    static func presets(language: VoiceLanguage) -> [RoutineTemplate] {
        [
            RoutineTemplate(
                kind: .morningBrief,
                title: L10n.string("Morning Brief", language: language),
                prompt: L10n.string("Give me a concise morning briefing: today’s schedule, open tasks, and any upcoming reminders.", language: language),
                hour: 7, minute: 30, days: [1, 2, 3, 4, 5],
                createsActionableTasks: false
            ),
            RoutineTemplate(
                kind: .actionReview,
                title: L10n.string("Action Review", language: language),
                prompt: L10n.string("Review recent work in this workspace. List what needs my attention, the next step for each item, and any deadlines. Leave the sources unchanged.", language: language),
                hour: 7, minute: 30, days: [1, 2, 3, 4, 5],
                createsActionableTasks: true
            ),
            RoutineTemplate(
                kind: .weeklyReview,
                title: L10n.string("Weekly Review", language: language),
                prompt: L10n.string("Summarize the past week’s key progress, open loops, and top priorities for the coming week.", language: language),
                hour: 18, minute: 0, days: [0],
                createsActionableTasks: false
            )
        ]
    }
}

struct RoutineEditorDraft: Equatable {
    struct UpdatePayload: Equatable {
        let title: String?
        let prompt: String?
        let schedule: T3RoutineSchedule?

        var isEmpty: Bool {
            title == nil && prompt == nil && schedule == nil
        }
    }

    let existing: T3ScheduledRoutine?
    let initialSchedule: T3RoutineSchedule

    static var intervalOptions: [(minutes: Int, label: String)] {
        [
            (15, "Every 15 minutes"),
            (30, "Every 30 minutes"),
            (60, "Every hour"),
            (120, "Every 2 hours"),
            (240, "Every 4 hours"),
            (360, "Every 6 hours"),
            (720, "Every 12 hours"),
            (1440, "Every 24 hours")
        ]
    }

    var title: String
    var prompt: String
    var createActionableTasks: Bool
    var scheduleKind: T3RoutineSchedule.Kind
    var selectedTime: Date
    var selectedWeekdays: Set<Int>
    var intervalMinutes: Int
    var oneTimeDate: Date

    init(existing: T3ScheduledRoutine?, now: Date = Date()) {
        self.existing = existing
        let split = RoutineTaskPromptContract.split(existing?.prompt ?? "")
        title = existing?.title ?? ""
        prompt = split.prompt
        createActionableTasks = split.hasContract
        scheduleKind = existing?.schedule.type ?? .fixedTime
        selectedTime = existing?.schedule.fixedTimeDate ?? T3RoutineSchedule.clockTime(hour: 7, minute: 30)
        selectedWeekdays = [1, 2, 3, 4, 5]
        intervalMinutes = 60
        oneTimeDate = now.addingTimeInterval(3600)

        if let schedule = existing?.schedule {
            switch schedule.type {
            case .fixedTime:
                let days = schedule.weekdays ?? []
                selectedWeekdays = days.isEmpty ? Set(0...6) : Set(days)
            case .interval:
                intervalMinutes = Self.intervalOptions.first { $0.minutes * 60_000 == schedule.everyMs }?.minutes ?? -1
            case .once:
                oneTimeDate = DateDisplay.parseISO(schedule.runAt) ?? oneTimeDate
            case .webhook, .unknown:
                break
            }
        }
        self.initialSchedule = Self.buildSchedule(
            kind: scheduleKind,
            selectedTime: selectedTime,
            selectedWeekdays: selectedWeekdays,
            intervalMinutes: intervalMinutes,
            oneTimeDate: oneTimeDate,
            existing: existing
        )
    }

    var isPromptMissing: Bool {
        existing != nil && existing?.prompt == nil
    }

    mutating func applyTemplate(_ template: RoutineTemplate) {
        title = template.title
        prompt = template.prompt
        createActionableTasks = template.createsActionableTasks
        scheduleKind = .fixedTime
        selectedWeekdays = template.days
        selectedTime = T3RoutineSchedule.clockTime(hour: template.hour, minute: template.minute)
    }

    var currentSchedule: T3RoutineSchedule {
        Self.buildSchedule(
            kind: scheduleKind,
            selectedTime: selectedTime,
            selectedWeekdays: selectedWeekdays,
            intervalMinutes: intervalMinutes,
            oneTimeDate: oneTimeDate,
            existing: existing
        )
    }

    private static func buildSchedule(
        kind: T3RoutineSchedule.Kind,
        selectedTime: Date,
        selectedWeekdays: Set<Int>,
        intervalMinutes: Int,
        oneTimeDate: Date,
        existing: T3ScheduledRoutine?
    ) -> T3RoutineSchedule {
        switch kind {
        case .fixedTime:
            let comps = T3RoutineSchedule.clockCalendar.dateComponents([.hour, .minute], from: selectedTime)
            let hh = String(format: "%02d", comps.hour ?? 8)
            let mm = String(format: "%02d", comps.minute ?? 0)
            let days = selectedWeekdays.count == 7 || selectedWeekdays.isEmpty ? nil : Array(selectedWeekdays).sorted()
            return T3RoutineSchedule(type: .fixedTime, timeOfDay: "\(hh):\(mm)", weekdays: days,
                                     timeZone: existing?.timeZone)
        case .interval:
            if intervalMinutes == -1, let existing { return existing.schedule }
            return T3RoutineSchedule(type: .interval, everyMs: intervalMinutes * 60_000)
        case .once:
            let iso = ISO8601DateFormatter().string(from: oneTimeDate)
            return T3RoutineSchedule(type: .once, runAt: iso)
        case .webhook, .unknown:
            return existing?.schedule ?? T3RoutineSchedule(type: kind)
        }
    }

    var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Keep Markdown indentation and line breaks intact, including on prompt edits.
    var decoratedPrompt: String {
        // Preserve the exact saved contract during title or schedule edits.
        if let original = existing?.prompt {
            let split = RoutineTaskPromptContract.split(original)
            if split.prompt == prompt && split.hasContract == createActionableTasks { return original }
        }
        return RoutineTaskPromptContract.decorate(prompt, enabled: createActionableTasks)
    }

    var hasChanges: Bool {
        guard !isPromptMissing else { return false }
        if scheduleKind == .fixedTime && selectedWeekdays.isEmpty { return true }
        if existing != nil { return updatePayload != nil }
        return !title.isEmpty || !prompt.isEmpty || createActionableTasks || currentSchedule != initialSchedule
    }

    var canSaveContent: Bool {
        hasChanges && (scheduleKind != .fixedTime || !selectedWeekdays.isEmpty)
            && !trimmedTitle.isEmpty && !RoutineTaskPromptContract.strip(prompt).allSatisfy(\.isWhitespace)
    }

    var updatePayload: UpdatePayload? {
        guard let existing, let originalSavedPrompt = existing.prompt else { return nil }
        let nextTitle = (title == existing.title || trimmedTitle == existing.title) ? nil : trimmedTitle
        let decorated = decoratedPrompt
        let nextPrompt = decorated == originalSavedPrompt ? nil : decorated
        let nextSchedule = currentSchedule == initialSchedule ? nil : currentSchedule
        let payload = UpdatePayload(title: nextTitle, prompt: nextPrompt, schedule: nextSchedule)
        return payload.isEmpty ? nil : payload
    }
}

extension T3RoutineRun {
    func predatesLatestRun(of routine: T3ScheduledRoutine) -> Bool {
        guard !isPreviousReport, routine.lastRunStatus == "succeeded" else { return true }
        guard let last = DateDisplay.parseISO(routine.lastRunAt) else { return false }
        guard let finished = DateDisplay.parseISO(completedAt ?? startedAt) else { return true }
        return finished < last
    }
}
