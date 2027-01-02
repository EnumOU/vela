import SwiftUI
import VelaCore

extension T3ScheduledRoutine {
    func stateLabel(language: VoiceLanguage) -> String {
        if blockedByPolicy != nil { return L10n.string("Blocked", language: language) }
        switch enabledState {
        case true: return L10n.string("Enabled", language: language)
        case false: return L10n.string("Paused", language: language)
        default: return L10n.string("State unknown", language: language)
        }
    }

    func outcomeLabel(language: VoiceLanguage) -> String {
        switch lastRunStatus {
        case "never": return L10n.string("Never run", language: language)
        case "running": return L10n.string("Running", language: language)
        case "succeeded": return L10n.string("Last run succeeded", language: language)
        case "failed": return L10n.string("Last run failed", language: language)
        default: return L10n.string("Outcome unknown", language: language)
        }
    }
}

struct RoutinesView: View {
    let controller: VoiceSessionController
    @Binding var showSettings: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selectedRoutineID: String?
    @State private var afterEditingID: String?
    @State private var showNewRoutine = false
    @State private var editing: T3ScheduledRoutine?
    @Environment(\.edition) private var edition
    @Environment(\.locale) private var locale
    private var estonian: Bool { language == .estonian }
    private var routinesStore: RoutinesStore { controller.routinesStore }
    private var connection: ConnectionStore { controller.connection }
    private var chat: ChatStore { controller.chat }
    private var language: VoiceLanguage { connection.settings.language }

    var body: some View {
        NavigationStack {
            Group {
                if !connection.isActiveInstanceConnected {
                    ContentUnavailableView {
                        Label("Not Connected", systemImage: "bolt.horizontal.circle")
                    } description: {
                        Text("Connect a server to create and manage routines.")
                    } actions: {
                        if connection.activeInstance == nil {
                            Button("Connect T3 Code") { connection.startConnection() }.primaryControl()
                        } else {
                            Button("Open Settings") { showSettings = true }.primaryControl()
                        }
                    }
                } else {
                    inventory(at: Date())
                        .id(edition.day)
                }
            }
            .navigationDestination(item: $selectedRoutineID) { id in
                if let row = routinesStore.routines.first(where: { $0.id == id }) {
                    RoutineDetailsView(controller: controller, routine: row)
                } else {
                    ContentUnavailableView("Routine Unavailable", systemImage: "repeat")
                }
            }
            .pageHeader {
                VelaTopBar(title: "Routines") {
                    if connection.isActiveInstanceConnected {
                        Button { showNewRoutine = true } label: {
                            Label("New Routine", systemImage: "plus").pageIcon()
                        }
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(connection.assistantProjectId == nil)
                    }
                    Button { showSettings = true } label: {
                        Label("Settings", systemImage: "gearshape").pageIcon()
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
            }
        }
        .id(connection.activeInstanceId)
        .onChange(of: connection.activeInstanceId) { _, _ in
            editing = nil
            showNewRoutine = false
            selectedRoutineID = nil
            afterEditingID = nil
        }
        .onAppear {
            if connection.isActiveInstanceConnected {
                Task { await routinesStore.refreshForTabEntry() }
            }
        }
        .sheet(item: $editing) { saved in
            RoutineEditorSheet(routinesStore: routinesStore, connection: connection, existing: saved)
        }
        .sheet(isPresented: $showNewRoutine, onDismiss: {
            selectedRoutineID = afterEditingID
            afterEditingID = nil
        }) {
            RoutineEditorSheet(routinesStore: routinesStore, connection: connection, existing: nil) { id in
                afterEditingID = id
            }
        }
    }

    private func inventory(at now: Date) -> some View {
        let agenda = RoutineAgenda(routinesStore.routines, now: now)
        return List {
            if let error = routinesStore.routinesError, !routinesStore.isRefreshingRoutines {
                FeedNotice(message: Text(verbatim: error)) {
                    Task { await routinesStore.refreshManually() }
                }
                .feedRow()
            } else if routinesStore.routines.isEmpty {
                if routinesStore.isRefreshingRoutines || chat.isRefreshingWorkspace {
                    InlineProgress(title: "Loading routines…").feedRow()
                } else {
                    FeedEmptyState(title: Text("No routines in this workspace."),
                                   guidance: Text("Tap + to create a routine.")).feedRow()
                }
            }
            ForEach(agenda.days.keys.sorted(), id: \.self) { day in
                let entries = agenda.days[day] ?? []
                let calendar = Calendar.autoupdatingCurrent
                let dayTitle = calendar.isDateInToday(day) ? L10n.string("Today", language: language)
                    : calendar.isDateInTomorrow(day) ? (estonian ? "Homme" : "Tomorrow")
                    : day.formatted(.dateTime.weekday(.wide).locale(locale))
                sectionTitle(dayTitle, date: day)
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    let first = entry.id == agenda.firstID
                    if first {
                        NextRoutineCard(store: routinesStore, entry: entry, language: language,
                                        edit: { editing = $0 }, open: { selectedRoutineID = entry.id })
                            .feedRow()
                    } else {
                        let starts = index == 0 || entries[index - 1].id == agenda.firstID
                        timelineRow(entry, starts: starts, ends: index == entries.count - 1)
                    }
                }
            }
            if !agenda.other.isEmpty {
                sectionTitle(estonian ? "Muud rutiinid" : "Other routines")
                ForEach(agenda.other) { routine in otherRow(routine, paused: false) }
            }
            if !agenda.paused.isEmpty {
                sectionTitle(L10n.string("Paused", language: language))
                ForEach(agenda.paused) { routine in otherRow(routine, paused: true) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .foregroundStyle(AppTheme.ink)
        .refreshable { await routinesStore.refreshManually() }
    }

    private func sectionTitle(_ title: String, date: Date? = nil) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            Text(verbatim: title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if let date {
                if !typeSize.isAccessibilitySize { Spacer() }
                Text(date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().locale(locale)))
                    .font(.subheadline).foregroundStyle(AppTheme.supportingText)
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 16)
        .padding(.bottom, 6)
        .feedRow()
    }

    private func timelineRow(_ entry: RoutineAgenda.Entry, starts: Bool, ends: Bool) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return Button { selectedRoutineID = entry.id } label: {
            layout {
                Text(verbatim: entry.clock)
                    .font(.body.monospacedDigit().weight(.medium))
                    .frame(minWidth: 62, alignment: .trailing)
                if !typeSize.isAccessibilitySize {
                    Color.clear.frame(width: 11)
                        .overlay {
                            GeometryReader { rail in
                                let y: CGFloat = 10
                                let x = rail.size.width / 2
                                Path { path in
                                    if !starts {
                                        path.move(to: CGPoint(x: x, y: -16))
                                        path.addLine(to: CGPoint(x: x, y: y - 5))
                                    }
                                    if !ends {
                                        path.move(to: CGPoint(x: x, y: y + 5))
                                        path.addLine(to: CGPoint(x: x, y: rail.size.height + 16))
                                    }
                                }
                                .stroke(AppTheme.supportingText.opacity(0.45), lineWidth: 1)
                                Circle().strokeBorder(AppTheme.supportingText, lineWidth: 1.5)
                                    .frame(width: 11, height: 11).position(x: x, y: y)
                            }
                        }
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.routine.title).font(.headline)
                    Text(verbatim: RoutineAgenda.cadence(entry.routine.schedule, language: language))
                        .font(.subheadline).foregroundStyle(AppTheme.supportingText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(AppTheme.supportingText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 16)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .multilineTextAlignment(.leading)
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func otherRow(_ routine: T3ScheduledRoutine, paused: Bool) -> some View {
        let blocked = routine.blockedByPolicy != nil
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 10))
        return Button { selectedRoutineID = routine.id } label: {
            HStack(spacing: 12) {
                Image(systemName: blocked ? "lock.fill" : paused ? "pause.fill" :
                        routine.schedule.type == .webhook ? "bolt.fill" : "repeat")
                    .font(.subheadline)
                    .foregroundStyle(blocked ? AppTheme.destructive : paused ? AppTheme.supportingText : AppTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(AppTheme.surfaceSubtle, in: Circle())
                layout {
                    Text(verbatim: routine.title).font(.body.weight(.medium))
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    if blocked {
                        Text(verbatim: estonian ? "Reeglitega blokeeritud" : "Blocked by policy")
                            .foregroundStyle(AppTheme.destructive)
                    } else if routine.enabledState == nil {
                        Text("State unknown")
                    } else {
                        Text(verbatim: routine.schedule.type == .fixedTime && routine.schedule.fixedTimeDate != nil
                             ? DateDisplay.scheduleSummary(routine.schedule, language: language)
                             : RoutineAgenda.cadence(routine.schedule, language: language))
                    }
                }
                .font(.footnote.weight(.medium))
                Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(AppTheme.supportingText)
            }
            .padding(.horizontal, 6)
            .multilineTextAlignment(.leading)
            .formControlTarget()
        }
        .buttonStyle(.plain)
        .feedRow()
    }
}

private struct NextRoutineCard: View {
    let store: RoutinesStore
    let entry: RoutineAgenda.Entry
    let language: VoiceLanguage
    let edit: (T3ScheduledRoutine) -> Void
    let open: () -> Void
    @State private var confirmRun = false
    @State private var details: T3ScheduledRoutine?
    @State private var failed = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let routine = entry.routine
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 14))
        return VStack(alignment: .leading, spacing: 14) {
            Button(action: open) {
                layout {
                    Text(verbatim: entry.clock)
                        .font(.title2.monospacedDigit().bold()).foregroundStyle(AppTheme.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: routine.title).font(.headline)
                        Text(verbatim: RoutineAgenda.cadence(routine.schedule, language: language))
                            .font(.subheadline).foregroundStyle(AppTheme.supportingText)
                    }
                    if !typeSize.isAccessibilitySize { Spacer() }
                    Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(AppTheme.supportingText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            layout {
                Button(language == .estonian ? "Käivita kohe" : "Run now", systemImage: "play.fill") {
                    confirmRun = true
                }
                .buttonStyle(EmberActionStyle(expand: false))
                .disabled(details == nil || details?.blockedByPolicy != nil || details?.lastRunStatus == "running"
                          || routine.lastRunStatus == "running")
                .confirmationDialog("Run this schedule once?", isPresented: $confirmRun, titleVisibility: .visible) {
                    Button("Run Now") {
                        if let details { Task { await store.runRoutineNow(details) } }
                    }
                } message: {
                    Text(verbatim: routine.title)
                    Text("T3 Code will run the saved routine once without changing the schedule.")
                }
                Button("Edit", systemImage: "pencil") {
                    if let details { edit(details) }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.accent)
                .buttonStyle(.plain)
                .formControlTarget()
                .disabled(details?.prompt == nil)
                if !typeSize.isAccessibilitySize { Spacer() }
                Button(action: open) {
                    Label("Details", systemImage: "ellipsis").labelStyle(.iconOnly)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .disabled(store.busyRoutines.contains(routine.id))
            if failed { Text("Saved prompt unavailable.").font(.footnote) }
            if let feedback = store.routineFeedback[routine.id] { Text(feedback).font(.footnote) }
        }
        .padding(16)
        .velaCard(cornerRadius: 22)
        .task(id: routine) {
            confirmRun = false
            details = nil
            failed = false
            do { details = try await store.routineDetails(routine) }
            catch { if !Task.isCancelled { failed = true } }
        }
    }
}

extension T3RoutineRun {
    var statusLabel: LocalizedStringKey {
        switch status {
        case "completed", "succeeded": return "Completed"
        case "running": return "Running"
        case "pending": return "Pending"
        case "queued": return "Queued"
        case "failed": return "Failed"
        case "cancelled", "canceled": return "Cancelled"
        case "interrupted": return "Interrupted"
        case "waiting": return "Waiting"
        default: return "Status unknown"
        }
    }
}

struct RoutineDetailsView: View {
    let controller: VoiceSessionController
    let routine: T3ScheduledRoutine
    @State private var details: T3ScheduledRoutine?
    @State private var runs: [T3RoutineRun] = []
    @State private var loading = true
    @State private var promptError: String?
    @State private var historyFailed = false
    @State private var chatError: String?
    @State private var suggestionError: String?
    @State private var editing: T3ScheduledRoutine?
    @State private var confirmDelete = false
    @State private var confirmRun = false
    @State private var confirmResume = false
    @State private var revision = UUID()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    private var routinesStore: RoutinesStore { controller.routinesStore }
    private var routineTasks: RoutineTaskStore { controller.routineTasks }
    private var connection: ConnectionStore { controller.connection }
    private var chat: ChatStore { controller.chat }
    private var language: VoiceLanguage { connection.settings.language }
    private var busy: Bool { routinesStore.busyRoutines.contains(routine.id) }

    var body: some View {
        Group {
            if let current = routinesStore.currentRoutine(routine) {
                List {
                    Section {
                        LabeledContent("State", value: current.stateLabel(language: language))
                        if let blocked = current.blockedByPolicy {
                            Label(blocked, systemImage: "lock")
                            if let enabled = current.enabledState {
                                LabeledContent("Enabled", value: L10n.string(enabled ? "Yes" : "No", language: language))
                            }
                        }
                        LabeledContent("Trigger", value: current.schedule.type == .fixedTime &&
                                       current.schedule.fixedTimeDate == nil && DateDisplay.parseISO(current.nextRunAt) != nil
                                       ? RoutineAgenda.cadence(current.schedule, language: language)
                                       : DateDisplay.scheduleSummary(current.schedule, language: language))
                        LabeledContent("Time zone", value: current.timeZone ?? L10n.string("Not reported", language: language))
                        LabeledContent("Next run", value: nextRun(current))
                        LabeledContent("Outcome", value: current.outcomeLabel(language: language))
                        if let date = DateDisplay.parseISO(current.lastRunAt) {
                            LabeledContent("Last run", value: DateDisplay.timestamp(date, language: language))
                        }
                    }
                    if let threadId = current.boundThreadId {
                        latestRunFindings(current, threadId: threadId)
                        latestReport(current, threadId: threadId)
                    }
                    controls(current)
                    instruction(current)
                    history(current)
                }
                .labeledContentStyle(DetailValueStyle())
                .textSelection(.enabled)
                .detailHeader(Text(verbatim: current.title))
                .refreshable {
                    await routinesStore.refreshRoutines()
                    revision = UUID()
                }
                .onChange(of: current) { old, updated in
                    if old.boundThreadId != updated.boundThreadId {
                        editing = nil
                        confirmRun = false
                        confirmResume = false
                        confirmDelete = false
                    }
                    details = nil
                    runs = []
                    revision = UUID()
                }
                .task(id: revision) { await load(current) }
                .sheet(item: $editing, onDismiss: { revision = UUID() }) { saved in
                    RoutineEditorSheet(routinesStore: routinesStore, connection: connection, existing: saved)
                }
            } else {
                ContentUnavailableView("Routine Unavailable", systemImage: "repeat")
            }
        }
    }

    @ViewBuilder
    private func latestRunFindings(_ current: T3ScheduledRoutine, threadId: String) -> some View {
        let outcome = routineTasks.outcome(for: current.id, boundThreadId: threadId)
        let historyGap = routineTasks.historyGap(for: current.id, boundThreadId: threadId)
        let expectsTasks = details?.prompt.map(RoutineTaskPromptContract.hasContract) ?? false
        let warning = outcome.flatMap {
            TasksPresentation.outcomeWarning(for: $0, expectsTasks: expectsTasks, language: language)
        }
        let latestRunId = outcome?.runId
            ?? routineTasks.activeReducerState?.routineStates[current.id]?.latestRunId
            ?? runs.first?.id
        let tasksFromRun = latestRunId.map {
            routineTasks.tasks(forRoutineId: current.id, runId: $0, boundThreadId: threadId)
        } ?? []
        let suggestionsFromRun = latestRunId.map {
            routineTasks.suggestions(forRoutineId: current.id, runId: $0)
        } ?? []
        let matchingReportRun = latestRunId.flatMap { TasksPresentation.report(for: $0, in: runs) }
        let isPreviousResult = current.lastRunStatus == "failed"
            || current.lastRunStatus == "running"
            || (runs.first != nil && runs.first?.id != latestRunId)
            || (matchingReportRun?.predatesLatestRun(of: current) ?? false)

        if !tasksFromRun.isEmpty || warning != nil || historyGap != nil {
            Section {
                if historyGap != nil {
                    Label("Some routine history is unavailable.", systemImage: "clock.arrow.circlepath")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)
                }
                if let warning {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(warning.title, systemImage: "exclamationmark.triangle")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.attention)
                        if let detail = warning.detail, !detail.isEmpty {
                            Text(verbatim: detail)
                                .font(.footnote)
                                .foregroundStyle(AppTheme.supportingText)
                        }
                        ForEach(Array(warning.issues.enumerated()), id: \.offset) { _, issue in
                            Text(verbatim: "• \(issue)")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.supportingText)
                        }
                    }
                    .padding(.vertical, 2)

                }
                if warning != nil || historyGap != nil {
                    if let matchingReportRun {
                        NavigationLink("View Report") {
                            RoutineRunDetails(run: matchingReportRun, routine: current, language: language)
                        }
                        .formControlTarget()
                    }
                    Button {
                        revision = UUID()
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                    .formControlTarget()
                    .disabled(loading)
                }

                ForEach(tasksFromRun) { task in
                    routineTaskRow(task)
                }
            } header: {
                Text(isPreviousResult
                     ? LocalizedStringKey("Tasks from previous run")
                     : LocalizedStringKey("Tasks from latest run"))
            }
        }

        if !suggestionsFromRun.isEmpty {
            Section {
                ForEach(suggestionsFromRun) { suggestion in
                    suggestionRow(suggestion)
                }
                if let suggestionError {
                    Label(suggestionError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                }
            } header: {
                Text("Suggestions")
            } footer: {
                Text("Suggestions need manual review and are not counted in the Tasks badge.")
                    .foregroundStyle(AppTheme.supportingText)
            }
        }
    }

    private func routineTaskRow(_ task: RoutineTaskRecord) -> some View {
        let primaryAction = TasksPresentation.primaryAction(for: task, chat: chat)
        let actionTitle = primaryAction.title(language: language)
        let now = routineTasks.now()
        let metadataLayout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 8))

        return HStack(alignment: .top, spacing: 10) {
            NavigationLink {
                TaskDetailsView(controller: controller, taskID: task.id)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: task.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.ink)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    if let summary = task.summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.footnote)
                            .foregroundStyle(AppTheme.supportingText)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    }
                    metadataLayout {
                        Text(taskSectionBadge(task))
                            .foregroundStyle(task.section == .settled ? AppTheme.settledCheck : AppTheme.accent)
                        if let dueAt = task.dueAt {
                            Text(DateDisplay.taskDueDate(dueAt, language: language))
                                .foregroundStyle(dueAt.isOverdue(at: now) ? AppTheme.destructive : AppTheme.supportingText)
                        }
                    }
                    .font(.caption)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }

            if task.triageState == .open || task.linkedThreadId != nil || primaryAction == .checkDelivery {
                Button {
                    _ = chat.openRoutineTask(task)
                } label: {
                    Image(systemName: primaryAction.systemImage)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(primaryAction == .checkDelivery ? AppTheme.attention : AppTheme.accent)
                        .frame(width: 38, height: 38)
                        .background(primaryAction == .checkDelivery ? AppTheme.attentionSoft : AppTheme.accentSoft, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "\(actionTitle), \(task.title)"))
            }
        }
        .padding(.vertical, 2)
    }

    private func taskSectionBadge(_ task: RoutineTaskRecord) -> String {
        switch task.section {
        case .open:
            return task.isUpdated
                ? L10n.string("Updated", language: language)
                : L10n.string("Open", language: language)
        case .inThread:
            return routineTasks.linkedThreadStatusLabel(for: task.identity)
                ?? L10n.string("In Thread", language: language)
        case .settled:
            return L10n.string("Settled", language: language)
        case .archived:
            return L10n.string("Archived", language: language)
        }
    }

    private func suggestionRow(_ record: RoutineTaskSuggestionRecord) -> some View {
        let item = record.suggestion
        let safeSourceURL = item.sourceURL.flatMap { RoutineTaskExtractor.validatedSourceURL($0.absoluteString) }
        let actionsLayout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))

        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: item.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.ink)
            if let summary = item.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.supportingText)
            }
            if let dueAt = item.dueAt {
                Text("Deadline · \(DateDisplay.taskDueDate(dueAt, language: language))")
                    .font(.caption)
                    .foregroundStyle(AppTheme.supportingText)
            }
            Text(TasksPresentation.suggestionReasonSummary(item.reasons, language: language))
                .font(.caption)
                .foregroundStyle(AppTheme.supportingText)

            actionsLayout {
                Button {
                    suggestionError = nil
                    do {
                        try chat.stageSuggestionFollowUp(record)
                    } catch {
                        suggestionError = error.localizedDescription
                    }
                } label: {
                    Label("Prepare Follow-Up in Chat", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .formControlTarget()

                if let safeSourceURL {
                    TaskSourceButton(url: safeSourceURL)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .formControlTarget()
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func latestReport(_ current: T3ScheduledRoutine, threadId: String) -> some View {
        let report = runs.first { $0.report != nil }
        let isPreviousReport = report?.predatesLatestRun(of: current) ?? false
        return Section {
            if current.lastRunStatus == "running" {
                Label("Routine is running. Refresh later or open the routine thread in Chat.", systemImage: "clock")
            } else if current.lastRunStatus == "failed" {
                Label("Last run failed", systemImage: "exclamationmark.triangle")
            }
            if loading {
                InlineProgress(title: "Loading…")
            } else if historyFailed {
                Label("Couldn’t load run history.", systemImage: "exclamationmark.triangle")
                Button("Retry") { revision = UUID() }
                    .formControlTarget()
            } else if let run = report, let text = run.report {
                let previous = run.predatesLatestRun(of: current)
                if let date = DateDisplay.parseISO(run.completedAt ?? run.startedAt) {
                    LabeledContent(previous ? LocalizedStringKey("Previous report") : LocalizedStringKey("Updated"),
                                   value: DateDisplay.timestamp(date, language: language))
                } else if previous {
                    Text("Previous report").font(.headline)
                }
                if run.reportIsPartial { Label("Partial report", systemImage: "text.append") }
                let preview = FeedPreview.text(text)
                if !preview.isEmpty {
                    Text(preview)
                        .lineLimit(6)
                }
                NavigationLink("View Report") {
                    RoutineRunDetails(run: run, routine: current, language: language)
                }
                .formControlTarget()
            } else if current.lastRunStatus != "running" {
                Text("Latest report unavailable. Check the routine thread in Chat.")
                    .foregroundStyle(AppTheme.supportingText)
            }
            Button("Open Routine Thread in Chat", systemImage: "bubble.left.and.bubble.right") {
                chat.openThreadInChat(threadId)
            }
            .formControlTarget()
        } header: {
            Text(isPreviousReport ? LocalizedStringKey("Previous report") : LocalizedStringKey("Latest report"))
        } footer: {
            Text("Opens the shared thread where this routine posts its reports.")
                .foregroundStyle(AppTheme.supportingText)
        }
    }

    private func nextRun(_ current: T3ScheduledRoutine) -> String {
        if let date = DateDisplay.parseISO(current.nextRunAt) {
            return DateDisplay.nextRun(date, for: current.schedule, language: language)
        }
        if current.enabledState == false { return L10n.string("Paused", language: language) }
        return L10n.string("Not reported", language: language)
    }

    @ViewBuilder private func controls(_ current: T3ScheduledRoutine) -> some View {
        Section {
            if let enabled = current.enabledState {
                Button(enabled ? LocalizedStringKey("Pause") : LocalizedStringKey("Enable Schedule"),
                       systemImage: enabled ? "pause" : "play") {
                    if enabled {
                        Task {
                            await routinesStore.toggleRoutine(current)
                            revision = UUID()
                        }
                    } else {
                        confirmResume = true
                    }
                }
                .disabled(!enabled && (current.blockedByPolicy != nil || details == nil))
                .confirmationDialog("Enable scheduled runs?",
                                    isPresented: $confirmResume, titleVisibility: .visible) {
                    Button("Enable") {
                        Task {
                            await routinesStore.toggleRoutine(details ?? current)
                            revision = UUID()
                        }
                    }
                } message: {
                    Text("The host will run the saved prompt on schedule.")
                    Text(DateDisplay.scheduleSummary(current.schedule, language: language))
                }
            }
            Button("Run Now", systemImage: "play.circle") { confirmRun = true }
                .disabled(details == nil || current.blockedByPolicy != nil || current.lastRunStatus == "running")
                .confirmationDialog("Run this schedule once?",
                                    isPresented: $confirmRun, titleVisibility: .visible) {
                    Button("Run Now") {
                        Task {
                            await routinesStore.runRoutineNow(details ?? current)
                            revision = UUID()
                        }
                    }
                } message: {
                    Text("T3 Code will run the saved routine once without changing the schedule.")
                }
            Button("Edit", systemImage: "pencil") { editing = details }.disabled(details?.prompt == nil)
            Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                .foregroundStyle(.primary)
                .alert("Delete Routine?", isPresented: $confirmDelete) {
                    Button("Delete", role: .destructive) {
                        Task {
                            await routinesStore.deleteRoutine(current)
                            if routinesStore.currentRoutine(current) == nil { dismiss() }
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This permanently deletes the schedule from the host.")
                }
            if busy { InlineProgress(title: "Waiting for host confirmation…") }
            if let feedback = routinesStore.routineFeedback[current.id] { Text(feedback) }
        } footer: {
            Text("Pausing prevents future checks. An active run can still finish.")
                .foregroundStyle(AppTheme.supportingText)
        }
        .disabled(busy)
    }

    private func instruction(_ current: T3ScheduledRoutine) -> some View {
        Section {
            if let project = current.projectId {
                LabeledContent("Project", value: project)
            }
            LabeledContent("Schedule ID", value: current.id)
            if let details, let prompt = details.prompt {
                let split = RoutineTaskPromptContract.split(prompt)
                LabeledContent("Actionable tasks", value: L10n.string(split.hasContract ? "On" : "Off", language: language))
                if !split.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(verbatim: split.prompt)
                }
                Text("Review and edit a copy in Chat. This leaves it unsent and keeps the schedule unchanged.")
                    .font(.footnote).foregroundStyle(AppTheme.supportingText)
                Button("Prepare New Chat with Prompt", systemImage: "bubble.left") {
                    do { try routinesStore.prepareRoutineChat(details) }
                    catch { chatError = error.localizedDescription }
                }
                if let chatError { Text(chatError) }
            } else if let promptError {
                Label(promptError, systemImage: "exclamationmark.triangle")
                Button("Retry") { revision = UUID() }
            } else {
                InlineProgress(title: "Loading prompt…")
            }
        } header: {
            Text("Prompt and access").foregroundStyle(AppTheme.supportingText)
        }
    }

    private func history(_ current: T3ScheduledRoutine) -> some View {
        Section {
            if loading {
                InlineProgress(title: "Loading…")
            } else if historyFailed {
                Text("Couldn’t load run history.")
            } else if runs.isEmpty {
                Text("No verified run history available.")
            } else {
                ForEach(runs) { run in
                    NavigationLink {
                        RoutineRunDetails(run: run, routine: current, language: language)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(run.statusLabel)
                            Text(DateDisplay.parseISO(run.startedAt).map { DateDisplay.timestamp($0, language: language) } ?? run.id)
                                .font(.subheadline).foregroundStyle(AppTheme.supportingText)
                        }
                    }
                }
            }
        } header: {
            Text("Recent runs").foregroundStyle(AppTheme.supportingText)
        } footer: {
            Text("Only recent runs with a matching scheduler receipt appear here. History may be incomplete.")
                .foregroundStyle(AppTheme.supportingText)
        }
    }

    private func load(_ current: T3ScheduledRoutine) async {
        loading = true
        promptError = nil
        details = nil
        do {
            details = try await routinesStore.routineDetails(current)
        } catch {
            guard !Task.isCancelled else { return }
            promptError = L10n.string("Saved prompt unavailable.", language: language)
        }
        do {
            let history = current.boundThreadId == nil ? [] : try await routinesStore.routineRuns(current)
            guard !Task.isCancelled else { return }
            runs = history
            historyFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            runs = []
            historyFailed = true
        }
        loading = false
    }
}

private struct RoutineRunDetails: View {
    let run: T3RoutineRun
    let routine: T3ScheduledRoutine
    let language: VoiceLanguage

    var body: some View {
        List {
            LabeledContent("Routine", value: routine.title)
            LabeledContent("Trigger", value: L10n.string(run.manual ? "Manual" : "Scheduled", language: language))
            LabeledContent("Status") { Text(run.statusLabel) }
            if let start = DateDisplay.parseISO(run.startedAt) {
                LabeledContent("Started", value: DateDisplay.timestamp(start, language: language))
            }
            if let end = DateDisplay.parseISO(run.completedAt) {
                LabeledContent("Finished", value: DateDisplay.timestamp(end, language: language))
            }
            if let report = run.report {
                let displayReport = RoutineTaskExtractor.displayText(from: report)
                if run.predatesLatestRun(of: routine) { Text("Previous report").font(.headline) }
                if run.reportIsPartial { Label("Partial report", systemImage: "text.append") }
                if !displayReport.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MarkdownBlockView(text: displayReport)
                }
            }
            LabeledContent("Run ID", value: run.id)
            LabeledContent("Schedule ID", value: routine.id)
        }
        .textSelection(.enabled)
        .detailHeader(Text("Routine Run"))
    }
}

struct RoutineEditorSheet: View {
    let routinesStore: RoutinesStore
    let connection: ConnectionStore
    let existing: T3ScheduledRoutine?
    var openRoutine: ((String) -> Void)? = nil
    @State private var createAnother = false
    @Environment(\.dismiss) private var dismiss

    @State private var draft: RoutineEditorDraft
    @State private var isSaving: Bool = false
    @State private var editorServer: UUID?
    @State private var errorMessage: String?

    @Environment(\.dynamicTypeSize) private var typeSize

    init(
        routinesStore: RoutinesStore,
        connection: ConnectionStore,
        existing: T3ScheduledRoutine?,
        openRoutine: ((String) -> Void)? = nil
    ) {
        self.routinesStore = routinesStore
        self.connection = connection
        self.existing = existing
        self.openRoutine = openRoutine
        _draft = State(initialValue: RoutineEditorDraft(existing: existing))
    }

    private var language: VoiceLanguage { connection.settings.language }
    private var editorLocale: Locale { language == .estonian ? Locale(identifier: "et_EE") : .current }
    private var fieldLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
    }

    private var presets: [RoutineTemplate] {
        RoutineTemplate.presets(language: language)
    }

    private var frequencyPicker: some View {
        Picker("Frequency", selection: $draft.scheduleKind) {
            Text("Daily / Weekly").tag(T3RoutineSchedule.Kind.fixedTime)
            Text("Interval").tag(T3RoutineSchedule.Kind.interval)
            Text("One-Time").tag(T3RoutineSchedule.Kind.once)
        }
        .formControlTarget()
    }

    private var hasChanges: Bool {
        draft.hasChanges
    }

    private var weekdayNames: [String] {
        var calendar = Calendar.current
        calendar.locale = editorLocale
        return calendar.standaloneWeekdaySymbols
    }

    private var weekdays: some View {
        NavigationLink {
            List(DateDisplay.orderedWeekdays, id: \.self) { day in
                let selected = draft.selectedWeekdays.contains(day)
                Button {
                    if selected { draft.selectedWeekdays.remove(day) } else { draft.selectedWeekdays.insert(day) }
                } label: {
                    HStack {
                        Text(weekdayNames[day])
                            .foregroundStyle(.primary)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark")
                                .foregroundStyle(AppTheme.accent)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            .detailHeader(Text("Days"))
        } label: {
            LabeledContent("Days", value: DateDisplay.weekdaySummary(draft.selectedWeekdays, language: language))
                .labeledContentStyle(DetailValueStyle())
        }
    }

    private var matches: [T3ScheduledRoutine] {
        existing == nil ? routinesStore.matchingRoutines(title: draft.title) : []
    }

    private var canSave: Bool {
        draft.canSaveContent && !isSaving
            && editorServer == connection.activeInstanceId
            && (matches.isEmpty || createAnother)
    }

    var body: some View {
        NavigationStack {
            Form {
                if typeSize.isAccessibilitySize {
                    Text(existing == nil ? LocalizedStringKey("New Routine") : LocalizedStringKey("Edit Routine"))
                        .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                }
                if !matches.isEmpty {
                    Section("Existing routines") {
                        ForEach(matches) { row in
                            Button {
                                openRoutine?(row.id)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Open \(row.title)")
                                    Text(row.stateLabel(language: language) + " · " +
                                         DateDisplay.scheduleSummary(row.schedule, language: language))
                                    Text(row.id).font(.caption)
                                }
                            }
                        }
                        Toggle("Create another copy", isOn: $createAnother)
                    }
                }
                Section {
                    fieldLayout {
                        Text("Title").accessibilityHidden(true)
                        TextField("Morning Brief", text: $draft.title, axis: .vertical)
                            .formControlTarget()
                            .lineLimit(1...3)
                            .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                            .accessibilityLabel("Title")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Prompt")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.supportingText)
                            .accessibilityHidden(true)
                        TextField("What should Vela do?", text: $draft.prompt, axis: .vertical)
                            .formControlTarget()
                            .lineLimit(3...6)
                            .accessibilityLabel("Prompt")
                    }
                    .padding(.vertical, 2)
                } header: {
                    fieldLayout {
                        Text("Routine")
                            .foregroundStyle(AppTheme.supportingText)
                        if !typeSize.isAccessibilitySize { Spacer() }
                        if existing == nil {
                            Menu("Templates") {
                                ForEach(presets) { preset in
                                    Button(preset.title) {
                                        draft.applyTemplate(preset)
                                    }
                                }
                            }
                            .font(.subheadline)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .textCase(nil)
                        }
                    }
                }

                Section {
                    Toggle("Create actionable tasks", isOn: $draft.createActionableTasks)
                        .formControlTarget()
                        .disabled(draft.isPromptMissing)
                } header: {
                    Text("Actionable tasks").foregroundStyle(AppTheme.supportingText)
                } footer: {
                    Text("Describe what to check in the prompt. Vela adds instructions for reporting tasks from any source. Turning this off keeps existing tasks.")
                        .foregroundStyle(AppTheme.supportingText)
                }

                Section(header: Text("Schedule").foregroundStyle(AppTheme.supportingText)) {
                    if draft.existing?.schedule.type == .unknown {
                        Text("This trigger is unavailable. Editing the title or prompt leaves it unchanged.")
                    } else if draft.existing?.schedule.type == .webhook {
                        LabeledContent("Trigger", value: L10n.string("Webhook", language: language))
                            .labeledContentStyle(DetailValueStyle())
                        Text("The webhook and its filters will stay unchanged.").font(.footnote)
                    } else {
                        if typeSize.isAccessibilitySize {
                            frequencyPicker.pickerStyle(.inline)
                        } else {
                            frequencyPicker
                        }
                    }

                    if draft.scheduleKind == .fixedTime {
                        DatePicker("Time", selection: $draft.selectedTime, displayedComponents: .hourAndMinute)
                            .environment(\.timeZone, T3RoutineSchedule.clockCalendar.timeZone)
                            .accessibilityLabel("Time")
                            .controlSize(.large)
                            .formControlTarget()

                        LabeledContent("Time zone", value: draft.existing?.timeZone ?? L10n.string("Server time", language: language))
                            .labeledContentStyle(DetailValueStyle())
                        weekdays
                    } else if draft.scheduleKind == .interval {
                        Picker("Repeat", selection: $draft.intervalMinutes) {
                            if let ms = draft.existing?.schedule.everyMs,
                               !RoutineEditorDraft.intervalOptions.contains(where: { $0.minutes * 60_000 == ms }) {
                                let minutes = (Double(ms) / 60_000).formatted(.number.locale(editorLocale))
                                Text("Custom · \(minutes) min").tag(-1)
                            }
                            ForEach(RoutineEditorDraft.intervalOptions, id: \.minutes) { option in
                                Text(LocalizedStringKey(option.label)).tag(option.minutes)
                            }
                        }
                        .formControlTarget()
                    } else if draft.scheduleKind == .once {
                        DatePicker("Run At", selection: $draft.oneTimeDate, in: Date()...)
                            .controlSize(.large)
                            .formControlTarget()
                    }
                }

                if existing == nil {
                    Text("New routines start paused. Run once or enable the schedule after saving.")
                        .font(.callout).foregroundStyle(AppTheme.supportingText)
                }
                if isSaving {
                    InlineProgress(title: "Saving routine…")
                }
            }
            .environment(\.locale, editorLocale)
            .disabled(isSaving)
            .alert("Couldn’t Save Routine", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(errorMessage ?? "")
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(AppTheme.canvas.ignoresSafeArea())
            .modifier(EditorHeader(title: existing == nil ? Text("New Routine") : Text("Edit Routine"),
                                   hasChanges: hasChanges, isBusy: isSaving, canSave: canSave,
                                   saveLabel: existing == nil ? "Save Paused" : "Save", save: saveRoutine))
            .onChange(of: draft.title) { createAnother = false }
            .onAppear {
                if editorServer == nil {
                    editorServer = connection.activeInstanceId
                }
            }
        }
        .interactiveDismissDisabled(hasChanges || isSaving)
    }

    private func saveRoutine() {
        guard canSave else { return }
        isSaving = true
        errorMessage = nil
        let snapshot = draft

        Task {
            do {
                let saved = try await routinesStore.saveRoutineDraft(snapshot)
                if snapshot.existing == nil, let saved, routinesStore.currentRoutine(saved) != nil {
                    openRoutine?(saved.id)
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }
}
