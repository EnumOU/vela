import SwiftUI
import VelaCore

/// Report links can point to any workspace service. Show the real destination before opening.
struct TaskSourceButton: View {
    let url: URL
    @Environment(\.openURL) private var openURL
    @State private var confirming = false

    var body: some View {
        Button {
            confirming = true
        } label: {
            Label("Open Source", systemImage: "arrow.up.right.square")
        }
        .alert("Open external link?", isPresented: $confirming) {
            Button("Open Source") { openURL(url) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: url.host() ?? url.absoluteString)
        }
    }
}

// MARK: - Testable Tasks Presentation State & Helpers

enum TasksScreenState: Equatable {
    case disconnectedNoServer
    case disconnectedSignedOut(serverName: String)
    case disconnectedNotConnected(serverName: String)
    case checking
    case scratch(workspaceTitle: String)
    case ambiguousWorkspace(workspaceTitle: String)
    case failedRefreshNoItems(message: String)
    case empty
    case content
}

enum RoutineTaskPrimaryAction: Equatable {
    case openThread(String)
    case checkDelivery
    case continueDraft
    case handleInNewThread

    var systemImage: String {
        switch self {
        case .openThread: return "bubble.left.and.bubble.right"
        case .checkDelivery: return "exclamationmark.circle"
        case .continueDraft: return "pencil"
        case .handleInNewThread: return "square.and.pencil"
        }
    }

    func title(language: VoiceLanguage) -> String {
        switch self {
        case .openThread:
            return L10n.string("Open Thread", language: language)
        case .checkDelivery:
            return L10n.string("Check Delivery", language: language)
        case .continueDraft:
            return L10n.string("Continue Draft", language: language)
        case .handleInNewThread:
            return L10n.string("Handle in New Thread", language: language)
        }
    }
}

struct RoutineRunWarning: Equatable {
    let title: String
    let detail: String?
    let issues: [String]
}

@MainActor
enum TasksPresentation {
    static func screenState(
        connection: ConnectionStore,
        chat: ChatStore,
        routinesStore: RoutinesStore,
        routineTasks: RoutineTaskStore,
        now: Date = Date()
    ) -> TasksScreenState {
        let language = connection.settings.language
        if connection.resetIncomplete || !connection.isActiveInstanceConnected {
            guard let server = connection.activeInstance else {
                return .disconnectedNoServer
            }
            if connection.isInstanceSignedOut(server) {
                return .disconnectedSignedOut(serverName: server.name)
            }
            return .disconnectedNotConnected(serverName: server.name)
        }

        let isBusy = chat.isRefreshingWorkspace || routinesStore.isRefreshingRoutines || routineTasks.isSyncingRoutines
        if routineTasks.activeScope != nil {
            let hasVisibleItems = !routineTasks.tasks(in: .open, now: now).isEmpty
                || !routineTasks.tasks(in: .inThread, now: now).isEmpty
                || !routineTasks.tasks(in: .settled, now: now).isEmpty
            if hasVisibleItems {
                return .content
            }
            if isBusy {
                return .checking
            }
            if let error = chat.workspaceError ?? routinesStore.routinesError ?? routineTasks.lastSyncError ?? routineTasks.persistenceError {
                return .failedRefreshNoItems(message: error)
            }
            return .empty
        }

        let server = connection.activeInstance
        let workspaceTitle = server?.assistantWorkspaceTitle ?? ""
        switch connection.workspaceCheck {
        case .ambiguous:
            return .ambiguousWorkspace(workspaceTitle: workspaceTitle)
        case .scratch:
            return .scratch(workspaceTitle: workspaceTitle)
        case .signedOut, .denied:
            return .disconnectedSignedOut(serverName: server?.name ?? "")
        case .unavailable:
            if isBusy { return .checking }
            return .failedRefreshNoItems(
                message: chat.workspaceError ?? connection.workspaceCheck.message(language: language)
            )
        case .checking, .ready:
            if isBusy { return .checking }
            if let error = chat.workspaceError ?? routinesStore.routinesError ?? routineTasks.lastSyncError {
                return .failedRefreshNoItems(message: error)
            }
            return .checking
        }
    }

    static func primaryAction(for task: RoutineTaskRecord, chat: ChatStore) -> RoutineTaskPrimaryAction {
        if let threadId = task.linkedThreadId {
            return .openThread(threadId)
        }
        if chat.hasPendingTaskDelivery(for: task) {
            return .checkDelivery
        }
        if chat.hasTaskDraft(for: task) {
            return .continueDraft
        }
        return .handleInNewThread
    }

    static func omittedFromLatestCheck(_ task: RoutineTaskRecord, in reducer: RoutineTaskReducerState?) -> Bool {
        let source = task.lastConfirmedSource
        guard let routine = reducer?.routineStates[source.routineId],
              routine.activeBoundThreadId == source.boundThreadId, routine.latestCoverage == .complete,
              let runID = routine.latestRunId else { return false }
        return runID != source.latestRunId
    }

    static func report(for runID: String, in runs: [T3RoutineRun]) -> T3RoutineRun? {
        runs.first { $0.id == runID && $0.report != nil }
    }

    static func shouldShowLastSeen(
        for task: RoutineTaskRecord,
        in reducer: RoutineTaskReducerState?,
        now: Date = Date()
    ) -> Bool {
        if let reducer {
            let primaryRoutine = reducer.routineStates[task.lastConfirmedSource.routineId]
            if let latestRunId = primaryRoutine?.latestRunId,
               latestRunId != task.lastConfirmedSource.latestRunId {
                return true
            }
            if reducer.hasStaleOrUnavailableProvenance(for: task.identity) {
                return true
            }
        }
        return now.timeIntervalSince(task.lastSeenAt) >= 86_400
    }

    static func sourceLabel(_ source: RoutineTaskSource) -> String {
        source.rawValue.replacingOccurrences(of: "_", with: " ")
    }

    static func actionLabel(_ action: RoutineTaskAction, language: VoiceLanguage) -> String {
        switch action {
        case .draftReply: return L10n.string("Draft Reply", language: language)
        case .review: return L10n.string("Review", language: language)
        }
    }

    static func suggestionReasonSummary(_ reasons: [RoutineTaskSuggestionReason], language: VoiceLanguage) -> String {
        if reasons.contains(.ambiguousMailbox) {
            return L10n.string("Source account could not be verified. Review manually.", language: language)
        }
        if reasons.contains(.conflictingDuplicate) {
            return L10n.string("Conflicting duplicates in this run. Review manually.", language: language)
        }
        return L10n.string("Missing stable task identity. Review manually.", language: language)
    }

    static func outcomeWarning(
        for outcome: RoutineTaskBindingOutcome,
        expectsTasks: Bool,
        language: VoiceLanguage
    ) -> RoutineRunWarning? {
        switch outcome.kind {
        case .failed:
            return RoutineRunWarning(
                title: L10n.string("Last verified run failed", language: language),
                detail: L10n.string("Existing tasks were kept. View the report or retry reading history.", language: language),
                issues: []
            )
        case .malformedEnvelope:
            let detail = parseFailureDetail(outcome.failureDetail, language: language)
            return RoutineRunWarning(
                title: L10n.string("Couldn’t read task output", language: language),
                detail: detail,
                issues: []
            )
        case .proseOnly:
            guard expectsTasks else { return nil }
            return RoutineRunWarning(
                title: L10n.string("No task block in latest run", language: language),
                detail: L10n.string("This routine is set to create actionable tasks, but the latest run returned prose only. Prior tasks were kept.", language: language),
                issues: []
            )
        case .extracted:
            switch outcome.coverage {
            case .unavailable:
                return RoutineRunWarning(
                    title: L10n.string("Source unavailable", language: language),
                    detail: L10n.string("The source could not be checked in this run. Existing tasks were kept.", language: language),
                    issues: outcome.issues
                )
            case .partial:
                return RoutineRunWarning(
                    title: L10n.string("Partial source coverage", language: language),
                    detail: L10n.string("Only part of the requested scope was checked. Unmentioned tasks were kept.", language: language),
                    issues: outcome.issues
                )
            case .complete, nil:
                if outcome.skippedItemCount > 0 || outcome.conflictCount > 0 {
                    var parts: [String] = []
                    if outcome.skippedItemCount > 0 {
                        parts.append(L10n.string("Skipped invalid items: \(outcome.skippedItemCount).", language: language))
                    }
                    if outcome.conflictCount > 0 {
                        parts.append(L10n.string("Conflicting task updates: \(outcome.conflictCount).", language: language))
                    }
                    return RoutineRunWarning(
                        title: L10n.string("Some items need review", language: language),
                        detail: parts.joined(separator: " "),
                        issues: outcome.issues
                    )
                }
                if !outcome.issues.isEmpty {
                    return RoutineRunWarning(
                        title: L10n.string("Source reported limitations", language: language),
                        detail: nil,
                        issues: outcome.issues
                    )
                }
                return nil
            }
        }
    }

    static func workspaceCoverageNotice(
        routineTasks: RoutineTaskStore,
        routines: [T3ScheduledRoutine],
        language: VoiceLanguage
    ) -> String? {
        let activeBindings = Set(routines.compactMap { routine -> RoutineTaskBindingKey? in
            guard let bound = routine.boundThreadId, !bound.isEmpty else { return nil }
            return RoutineTaskBindingKey(routineId: routine.id, boundThreadId: bound)
        })
        let outcomes = routineTasks.activeOutcomes.filter { key, _ in
            activeBindings.isEmpty || activeBindings.contains(key)
        }.values
        if outcomes.contains(where: { $0.kind == .extracted && $0.coverage == .unavailable }) {
            return L10n.string("A recent routine check could not reach its source. Existing tasks were kept.", language: language)
        }
        if outcomes.contains(where: { $0.kind == .extracted && $0.coverage == .partial }) {
            return L10n.string("A recent routine check had partial coverage. Existing tasks were kept.", language: language)
        }
        if outcomes.contains(where: { $0.kind == .malformedEnvelope }) {
            return L10n.string("A recent routine report had unreadable task output. Existing tasks were kept.", language: language)
        }
        return nil
    }

    private static func parseFailureDetail(_ code: String?, language: VoiceLanguage) -> String {
        guard let code else {
            return L10n.string("The task block could not be read. Prior tasks were kept.", language: language)
        }
        if code.hasPrefix("unsupported_version:") {
            return L10n.string("Unsupported task output version. Prior tasks were kept.", language: language)
        }
        switch code {
        case "unclosed_block":
            return L10n.string("The task block was incomplete or cut off. Prior tasks were kept.", language: language)
        case "malformed_json":
            return L10n.string("The task block contained malformed JSON. Prior tasks were kept.", language: language)
        default:
            return L10n.string("The task block could not be read. Prior tasks were kept.", language: language)
        }
    }
}

// MARK: - Tasks Tab View

struct TasksView: View {
    let controller: VoiceSessionController
    @Binding var showSettings: Bool

    private var connection: ConnectionStore { controller.connection }
    private var chat: ChatStore { controller.chat }
    private var routinesStore: RoutinesStore { controller.routinesStore }
    private var routineTasks: RoutineTaskStore { controller.routineTasks }
    private var language: VoiceLanguage { connection.settings.language }

    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedTaskID: String?
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var showSettledTasks = false
    @State private var archiveCandidate: RoutineTaskRecord?
    @State private var actionError: String?
    @State private var isConnecting = false
    @State private var connectError: String?

    private var usesSplitView: Bool {
        widthClass == .regular && heightClass == .regular
    }

    private var now: Date { routineTasks.now() }
    private var openTasks: [RoutineTaskRecord] { routineTasks.tasks(in: .open, now: now) }
    private var inThreadTasks: [RoutineTaskRecord] { routineTasks.tasks(in: .inThread, now: now) }
    private var settledTasks: [RoutineTaskRecord] { routineTasks.tasks(in: .settled, now: now) }

    private var screenState: TasksScreenState {
        TasksPresentation.screenState(
            connection: connection,
            chat: chat,
            routinesStore: routinesStore,
            routineTasks: routineTasks,
            now: now
        )
    }

    private var isRefreshing: Bool {
        chat.isRefreshingWorkspace || routinesStore.isRefreshingRoutines || routineTasks.isSyncingRoutines
    }

    private var transientRefreshError: String? {
        chat.workspaceError ?? routinesStore.routinesError ?? routineTasks.lastSyncError
    }

    var body: some View {
        Group {
            if usesSplitView && screenState == .content {
                NavigationSplitView(columnVisibility: $columns) {
                    tasksList
                        .pageHeader { masthead }
                        .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 480)
                } detail: {
                    Group {
                        if let taskID = selectedTaskID, let selected = routineTasks.task(forID: taskID), selected.triageState != .archived {
                            TaskDetailsView(controller: controller, taskID: taskID, onArchived: {
                                selectedTaskID = nil
                            })
                            .id(taskID)
                        } else {
                            ContentUnavailableView {
                                Label("Select a Task", systemImage: "checklist")
                            } description: {
                                Text("Choose a task to inspect details, local decisions, and follow-up options.")
                            }
                            .background(AppTheme.canvas.ignoresSafeArea())
                            .toolbar(.visible, for: .navigationBar)
                        }
                    }
                    .toolbar {
                        if columns != .detailOnly {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Hide Task List", systemImage: "sidebar.left") {
                                    columns = .detailOnly
                                }
                                .labelStyle(.iconOnly)
                            }
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack {
                    rootContent
                        .background(AppTheme.canvas.ignoresSafeArea())
                        .pageHeader { masthead }
                        .navigationDestination(item: $selectedTaskID) { taskID in
                            TaskDetailsView(controller: controller, taskID: taskID, onArchived: {
                                selectedTaskID = nil
                            })
                            .id(taskID)
                        }
                }
            }
        }
        .id(connection.activeInstanceId)
        .onChange(of: connection.activeInstanceId) { _, _ in
            selectedTaskID = nil
            archiveCandidate = nil
            actionError = nil
            connectError = nil
        }
        .onChange(of: connection.workspaceEpoch) { _, _ in
            selectedTaskID = nil
            archiveCandidate = nil
        }
        .onAppear {
            if connection.isActiveInstanceConnected {
                Task { await controller.refreshForTasksTabEntry() }
            }
        }
        .alert(
            "Archive Task?",
            isPresented: Binding(
                get: { archiveCandidate != nil },
                set: { if !$0 { archiveCandidate = nil } }
            ),
            presenting: archiveCandidate
        ) { task in
            Button("Archive", role: .destructive) {
                archiveTask(task)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Archiving mutes this task and any future updates for it on this device. The source and T3 conversations stay unchanged.")
        }
    }

    private var masthead: some View {
        EditionMasthead {
            if connection.isActiveInstanceConnected && isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Refreshing tasks")
            }
            if connection.isActiveInstanceConnected {
                Button {
                    Task { await controller.refreshWorkspace(silent: false) }
                } label: {
                    Label("Refresh tasks", systemImage: "arrow.clockwise").pageIcon()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(isRefreshing)
            }
            Button {
                showSettings = true
            } label: {
                Label("Settings", systemImage: "gearshape").pageIcon()
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }

    @ViewBuilder private var rootContent: some View {
        switch screenState {
        case .disconnectedNoServer:
            disconnectedView(server: nil, signedOut: false)
        case .disconnectedSignedOut:
            disconnectedView(server: connection.activeInstance, signedOut: true)
        case .disconnectedNotConnected:
            disconnectedView(server: connection.activeInstance, signedOut: false)
        case .checking:
            checkingView
        case .scratch(let title):
            scratchView(workspaceTitle: title)
        case .ambiguousWorkspace(let title):
            ambiguousWorkspaceView(workspaceTitle: title)
        case .failedRefreshNoItems(let message):
            failedRefreshView(message: message)
        case .empty:
            emptyListView
        case .content:
            tasksList
        }
    }

    // MARK: - Non-Content States

    private func disconnectedView(server: T3InstanceConfig?, signedOut: Bool) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                ContentUnavailableView {
                    Label {
                        if let server {
                            Text(signedOut ? "Signed out of \(server.name)" : "Connect to \(server.name)")
                        } else {
                            Text("Not Connected")
                        }
                    } icon: {
                        Image(systemName: "bolt.horizontal.circle")
                    }
                } description: {
                    VStack(spacing: 8) {
                        if let server {
                            if signedOut {
                                Text("Your session expired. Reconnect to view routine tasks.")
                            } else {
                                Text("Connect to \(server.name) to view routine tasks.")
                            }
                        } else {
                            Text("Connect a T3 Code workspace to view tasks created by your routines.")
                        }
                        Text("Task decisions and links to conversations stay on this device.")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.supportingText)
                        if let connectError {
                            Label(connectError, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.primary)
                        }
                    }
                } actions: {
                    if let server, server.authMode == .oauth {
                        Button {
                            connectActiveInstance(server)
                        } label: {
                            if isConnecting {
                                ProgressView("Connecting…")
                            } else {
                                Text(signedOut ? LocalizedStringKey("Reconnect") : LocalizedStringKey("Connect"))
                            }
                        }
                        .disabled(isConnecting)
                        .primaryControl()

                        Button("Open Settings") { showSettings = true }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                    } else if server == nil {
                        Button("Connect T3 Code") { connection.startConnection() }
                            .primaryControl()
                    } else {
                        Button("Open Settings") { showSettings = true }
                            .primaryControl()
                    }
                }
            }
            .padding(.top, 24)
        }
    }

    private var checkingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .controlSize(.large)
                .tint(AppTheme.accent)
            Text("Checking workspace and routines…")
                .font(.subheadline)
                .foregroundStyle(AppTheme.supportingText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scratchView(workspaceTitle: String) -> some View {
        ScrollView {
            ContentUnavailableView {
                Label("Workspace Not Matched", systemImage: "folder.badge.questionmark")
            } description: {
                VStack(spacing: 8) {
                    if workspaceTitle.isEmpty {
                        Text("Enter a project title in Settings to enable routine tasks. Scratch Chat remains available in Chat.")
                    } else {
                        Text("No project named “\(workspaceTitle)” was found. Scratch Chat remains available in Chat. Choose the exact project title in Settings to use Tasks.")
                    }
                    Text("Task decisions and links to conversations stay on this device.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)
                }
            } actions: {
                Button("Open Settings") { showSettings = true }
                    .primaryControl()
                Button("Open Chat") { controller.selectedTab = .chat }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                Button("Retry") {
                    Task { await controller.refreshWorkspace(silent: false) }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(.top, 24)
        }
    }

    private func ambiguousWorkspaceView(workspaceTitle: String) -> some View {
        ScrollView {
            ContentUnavailableView {
                Label("Ambiguous Workspace", systemImage: "exclamationmark.triangle")
            } description: {
                VStack(spacing: 8) {
                    Text(WorkspaceCheck.ambiguous.message(language: language))
                    if !workspaceTitle.isEmpty {
                        Text("Configured title: \(workspaceTitle)")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.supportingText)
                    }
                }
            } actions: {
                Button("Open Settings") { showSettings = true }
                    .primaryControl()
                Button("Retry") {
                    Task { await controller.refreshWorkspace(silent: false) }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(.top, 24)
        }
    }

    private func failedRefreshView(message: String) -> some View {
        ScrollView {
            ContentUnavailableView {
                Label("Couldn’t Load Tasks", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message)
            } actions: {
                Button("Retry") {
                    Task { await controller.refreshWorkspace(silent: false) }
                }
                .primaryControl()
                Button("Open Settings") { showSettings = true }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
            .padding(.top, 24)
        }
    }

    private var emptyListView: some View {
        List {
            tasksTitleHeader
            statusNotices

            VStack(alignment: .leading, spacing: 14) {
                FeedEmptyState(
                    title: Text("No tasks in this workspace."),
                    guidance: Text("Tasks appear here when an opted-in routine finds items that need your attention.")
                )
                Button("Open Routines") {
                    controller.selectedTab = .routines
                }
                .primaryControl()
            }
            .feedRow()
            .padding(.vertical, 8)

            deviceLocalFooter
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .foregroundStyle(AppTheme.ink)
        .refreshable {
            await controller.refreshWorkspace(silent: false)
        }
    }

    // MARK: - Main Tasks List

    private var tasksTitleHeader: some View {
        Text("Tasks")
            .font(.custom("Georgia", size: 40, relativeTo: .largeTitle))
            .tracking(-1.5)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 12)
            .listRowBackground(AppTheme.canvas)
            .listRowSeparator(.hidden)
    }

    @ViewBuilder private var statusNotices: some View {
        if let error = transientRefreshError, !isRefreshing {
            FeedNotice(message: Text(verbatim: error)) {
                Task { await controller.refreshWorkspace(silent: false) }
            }
            .feedRow()
        }
        if let error = actionError ?? routineTasks.persistenceError {
            FeedNotice(message: Text(verbatim: error), actionTitle: "Dismiss") {
                if actionError == nil { routineTasks.persistenceError = nil }
                actionError = nil
            }
            .feedRow()
        }
        if !routineTasks.activeHistoryGaps.isEmpty {
            FeedNotice(
                message: Text("Some routine history is unavailable."),
                symbol: "clock.arrow.circlepath",
                actionTitle: "Open Routines"
            ) {
                controller.selectedTab = .routines
            }
            .feedRow()
        }
        if let coverageNotice = TasksPresentation.workspaceCoverageNotice(
            routineTasks: routineTasks,
            routines: routinesStore.routines,
            language: language
        ) {
            FeedNotice(
                message: Text(verbatim: coverageNotice),
                symbol: "info.circle",
                actionTitle: "Open Routines"
            ) {
                controller.selectedTab = .routines
            }
            .feedRow()
        }
    }

    private var tasksList: some View {
        List {
            tasksTitleHeader
            statusNotices

            if !openTasks.isEmpty {
                Section {
                    ForEach(openTasks) { task in
                        openRow(task)
                    }
                } header: {
                    sectionHeader("Open", count: openTasks.count)
                }
            }

            if !inThreadTasks.isEmpty {
                Section {
                    ForEach(inThreadTasks) { task in
                        inThreadRow(task)
                    }
                } header: {
                    sectionHeader("In Thread", count: inThreadTasks.count)
                }
            }

            if !settledTasks.isEmpty {
                settledHeader(count: settledTasks.count)
                if showSettledTasks {
                    ForEach(settledTasks) { task in
                        settledRow(task)
                    }
                }
            }

            deviceLocalFooter
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListHeaderHeight, 30)
        .foregroundStyle(AppTheme.ink)
        .refreshable {
            await controller.refreshWorkspace(silent: false)
        }
    }

    private func sectionHeader(_ title: LocalizedStringKey, count: Int) -> some View {
        HStack(spacing: 12) {
            Text(title).feedHeading().layoutPriority(1)
            headingRule
            headingCount(count)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(Text(count, format: .number))
        .accessibilityAddTraits(.isHeader)
    }

    private var headingRule: some View {
        Rectangle()
            .fill(AppTheme.hairline)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private func headingCount(_ count: Int) -> some View {
        Text(verbatim: String(format: "%02d", count))
            .font(.system(.body, design: .serif).italic())
            .foregroundStyle(AppTheme.accent)
            .fixedSize()
    }

    private func settledHeader(count: Int) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                showSettledTasks.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                Text("Settled").feedHeading().layoutPriority(1)
                headingRule
                headingCount(count).accessibilityHidden(true)
                Image(systemName: showSettledTasks ? "chevron.down" : "chevron.forward")
                    .font(.caption.weight(.semibold))
            }
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settled")
        .accessibilityValue(showSettledTasks ? Text("Expanded, \(count)") : Text("Collapsed, \(count)"))
        .accessibilityAddTraits(.isHeader)
        .listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 22))
        .listRowSeparator(.hidden, edges: .bottom)
        .listRowBackground(AppTheme.canvas)
    }

    private var deviceLocalFooter: some View {
        Text("Task decisions and links to conversations stay on this device.")
            .font(.footnote)
            .foregroundStyle(AppTheme.supportingText)
            .padding(.vertical, 12)
            .feedRow()
    }

    // MARK: - Task Rows

    private func openRow(_ task: RoutineTaskRecord) -> some View {
        let primaryAction = TasksPresentation.primaryAction(for: task, chat: chat)
        let actionTitle = primaryAction.title(language: language)
        let routineName = chat.routineTitle(for: task)
        let showLastSeen = TasksPresentation.shouldShowLastSeen(
            for: task,
            in: routineTasks.activeReducerState,
            now: now
        )
        let isSelected = usesSplitView && selectedTaskID == task.id

        return HStack(alignment: .top, spacing: 10) {
            Button {
                selectedTaskID = task.id
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: task.title)
                            .font(.custom("Georgia", size: 20, relativeTo: .title3))
                            .foregroundStyle(AppTheme.ink)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        if let dueAt = task.dueAt {
                            dueBadge(dueAt)
                        }
                    }

                    Text(verbatim: "\(TasksPresentation.sourceLabel(task.identity.source)) · \(routineName)")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)

                    if let summary = task.summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.supportingText)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    }

                    openIndicators(task, primaryAction: primaryAction, showLastSeen: showLastSeen)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                _ = chat.openRoutineTask(task)
            } label: {
                Image(systemName: primaryAction.systemImage)
                    .font(.body.weight(.medium))
                    .foregroundStyle(primaryAction == .checkDelivery ? Color.orange : AppTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(AppTheme.surface, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "\(actionTitle), \(task.title)"))
        }
        .padding(.vertical, 6)
        .listRowBackground(isSelected ? AppTheme.surface : AppTheme.canvas)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                settleTask(task)
            } label: {
                Label("Settle", systemImage: "checkmark.circle")
            }
            .tint(AppTheme.accent)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                requestArchive(task)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .tint(.red)
        }
        .contextMenu {
            Button {
                _ = chat.openRoutineTask(task)
            } label: {
                Label(actionTitle, systemImage: primaryAction.systemImage)
            }
            Button {
                selectedTaskID = task.id
            } label: {
                Label("Task Details", systemImage: "info.circle")
            }
            Divider()
            Button {
                settleTask(task)
            } label: {
                Label("Settle", systemImage: "checkmark.circle")
            }
            Button(role: .destructive) {
                requestArchive(task)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
        }
    }

    @ViewBuilder
    private func openIndicators(
        _ task: RoutineTaskRecord,
        primaryAction: RoutineTaskPrimaryAction,
        showLastSeen: Bool
    ) -> some View {
        let hasDeliveryIssue = primaryAction == .checkDelivery
        let hasDraft = primaryAction == .continueDraft
        let hasLink = task.linkedThreadId != nil
        let showAny = hasDeliveryIssue || task.isUpdated || hasDraft || task.needsSourceCheck || hasLink || showLastSeen

        if showAny {
            VStack(alignment: .leading, spacing: 4) {
                if hasDeliveryIssue {
                    Label("Delivery unconfirmed", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
                if task.isUpdated {
                    Label("Updated", systemImage: "sparkles")
                        .foregroundStyle(AppTheme.accent)
                }
                if hasDraft {
                    Label("Draft", systemImage: "pencil")
                        .foregroundStyle(AppTheme.accent)
                }
                if task.needsSourceCheck {
                    Label("Check source", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if hasLink {
                    Label("Linked thread", systemImage: "bubble.left.and.bubble.right")
                        .foregroundStyle(AppTheme.supportingText)
                }
                if showLastSeen {
                    Text("Last seen · \(DateDisplay.timestamp(task.lastSeenAt, language: language))")
                        .foregroundStyle(AppTheme.supportingText)
                }
            }
            .font(.caption.weight(.medium))
        }
    }

    private func dueBadge(_ dueAt: RoutineTaskDueDate) -> some View {
        let overdue = dueAt.isOverdue(at: now)
        let formatted = DateDisplay.taskDueDate(dueAt, language: language)
        return Text(verbatim: overdue
                    ? "\(L10n.string("Overdue", language: language)) · \(formatted)"
                    : formatted)
            .font(.caption.weight(overdue ? .semibold : .medium))
            .foregroundStyle(overdue ? Color.red : AppTheme.supportingText)
            .layoutPriority(1)
    }

    private func inThreadRow(_ task: RoutineTaskRecord) -> some View {
        let status = task.linkedThreadDisplayStatus ?? .statusUnavailable
        let statusText = routineTasks.linkedThreadStatusLabel(for: task.identity)
            ?? L10n.string("Status unavailable", language: language)
        let isRefreshingStatus = routineTasks.isRefreshingLinkedThread(for: task.identity)
        let routineName = chat.routineTitle(for: task)
        let isSelected = usesSplitView && selectedTaskID == task.id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    _ = chat.openRoutineTask(task)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: task.title)
                                .font(.custom("Georgia", size: 19, relativeTo: .title3))
                                .foregroundStyle(AppTheme.ink)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            if let dueAt = task.dueAt {
                                dueBadge(dueAt)
                            }
                        }
                        Text(verbatim: "\(TasksPresentation.sourceLabel(task.identity.source)) · \(routineName)")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.supportingText)
                        linkedStatusBadge(status: status, label: statusText, isRefreshing: isRefreshingStatus)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open Thread")

                Button {
                    selectedTaskID = task.id
                } label: {
                    Image(systemName: "info.circle")
                        .font(.title3)
                        .foregroundStyle(AppTheme.supportingText)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "\(L10n.string("Task Details", language: language)), \(task.title)"))
            }

            if status == .statusUnavailable {
                Button {
                    Task { _ = await routineTasks.retryLinkedThreadStatus(for: task.identity) }
                } label: {
                    HStack(spacing: 6) {
                        if isRefreshingStatus {
                            ProgressView().controlSize(.small)
                        }
                        Text("Retry Status")
                    }
                    .font(.footnote.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .formControlTarget()
                .disabled(isRefreshingStatus)
            }
        }
        .padding(.vertical, 6)
        .listRowBackground(isSelected ? AppTheme.surface : AppTheme.canvas)
        .contextMenu {
            Button {
                _ = chat.openRoutineTask(task)
            } label: {
                Label("Open Thread", systemImage: "bubble.left.and.bubble.right")
            }
            Button {
                selectedTaskID = task.id
            } label: {
                Label("Task Details", systemImage: "info.circle")
            }
            if status == .statusUnavailable {
                Button {
                    Task { _ = await routineTasks.retryLinkedThreadStatus(for: task.identity) }
                } label: {
                    Label("Retry Status", systemImage: "arrow.clockwise")
                }
            }
            Divider()
            Button {
                settleTask(task)
            } label: {
                Label("Settle", systemImage: "checkmark.circle")
            }
            Button(role: .destructive) {
                requestArchive(task)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
        }
    }

    @ViewBuilder
    private func linkedStatusBadge(
        status: RoutineTaskLinkedThreadDisplayStatus,
        label: String,
        isRefreshing: Bool
    ) -> some View {
        HStack(spacing: 6) {
            if isRefreshing || status == .working {
                ProgressView()
                    .controlSize(.mini)
                    .tint(AppTheme.accent)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: statusSymbol(status))
                    .accessibilityHidden(true)
            }
            Text(verbatim: label)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(statusColor(status))
    }

    private func statusSymbol(_ status: RoutineTaskLinkedThreadDisplayStatus) -> String {
        switch status {
        case .working: return "clock"
        case .needsInput: return "questionmark.bubble"
        case .failed: return "exclamationmark.triangle"
        case .ready: return "checkmark.bubble"
        case .settled: return "checkmark.circle"
        case .archived: return "archivebox"
        case .statusUnavailable: return "exclamationmark.circle"
        }
    }

    private func statusColor(_ status: RoutineTaskLinkedThreadDisplayStatus) -> Color {
        switch status {
        case .working, .ready: return AppTheme.accent
        case .needsInput, .statusUnavailable: return .orange
        case .failed: return .red
        case .settled: return AppTheme.settledCheck
        case .archived: return AppTheme.supportingText
        }
    }

    private func settledRow(_ task: RoutineTaskRecord) -> some View {
        let routineName = chat.routineTitle(for: task)
        let isSelected = usesSplitView && selectedTaskID == task.id
        let metadataLayout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 8))

        return Button {
            selectedTaskID = task.id
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "checkmark")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.settledCheck)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: task.title)
                        .font(.system(.body, design: .serif))
                        .foregroundStyle(AppTheme.ink.opacity(0.84))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    metadataLayout {
                        Text(verbatim: "\(TasksPresentation.sourceLabel(task.identity.source)) · \(routineName)")
                        if chat.hasPendingTaskDelivery(for: task) {
                            Label("Delivery unconfirmed", systemImage: "exclamationmark.circle")
                        } else if task.linkedThreadId != nil {
                            Label("Linked thread", systemImage: "bubble.left.and.bubble.right")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(AppTheme.supportingText)
                }
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isSelected ? AppTheme.surface : AppTheme.canvas)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                requestArchive(task)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .tint(.red)

            Button {
                reopenTask(task)
            } label: {
                Label("Reopen", systemImage: "arrow.uturn.backward")
            }
            .tint(.orange)
        }
        .contextMenu {
            Button {
                reopenTask(task)
            } label: {
                Label("Reopen", systemImage: "arrow.uturn.backward")
            }
            if task.linkedThreadId != nil {
                Button {
                    _ = chat.openRoutineTask(task)
                } label: {
                    Label("Open Thread", systemImage: "bubble.left.and.bubble.right")
                }
            }
            Divider()
            Button(role: .destructive) {
                requestArchive(task)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
        }
    }

    // MARK: - Local Triage & Connection Actions (Zero Chat Launches)

    private func settleTask(_ task: RoutineTaskRecord) {
        actionError = nil
        Task {
            do {
                _ = try await routineTasks.settle(identity: task.identity, displayedVersion: task.version)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func reopenTask(_ task: RoutineTaskRecord) {
        actionError = nil
        Task {
            do {
                _ = try await routineTasks.reopen(identity: task.identity)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func requestArchive(_ task: RoutineTaskRecord) {
        if chat.hasPendingTaskDelivery(for: task) {
            actionError = L10n.string("Check delivery before archiving this task.", language: language)
        } else {
            archiveCandidate = task
        }
    }

    private func archiveTask(_ task: RoutineTaskRecord) {
        actionError = nil
        Task {
            do {
                _ = try await routineTasks.archive(identity: task.identity)
                if selectedTaskID == task.id {
                    selectedTaskID = nil
                }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func connectActiveInstance(_ instance: T3InstanceConfig) {
        isConnecting = true
        connectError = nil
        Task {
            do {
                try await connection.connectInstanceOAuth(instance)
            } catch {
                connectError = error.localizedDescription
            }
            isConnecting = false
        }
    }
}

// MARK: - Task Details View

struct TaskDetailsView: View {
    let controller: VoiceSessionController
    let taskID: String
    var onArchived: (() -> Void)? = nil

    private var connection: ConnectionStore { controller.connection }
    private var chat: ChatStore { controller.chat }
    private var routinesStore: RoutinesStore { controller.routinesStore }
    private var routineTasks: RoutineTaskStore { controller.routineTasks }
    private var language: VoiceLanguage { connection.settings.language }

    @Environment(\.dismiss) private var dismiss

    @State private var confirmArchiveTask = false
    @State private var confirmArchiveThread = false
    @State private var localActionError: String?
    @State private var threadActionError: String?

    private var task: RoutineTaskRecord? {
        guard let record = routineTasks.task(forID: taskID), record.triageState != .archived else {
            return nil
        }
        return record
    }

    var body: some View {
        Group {
            if let task {
                detailList(for: task)
                    .labeledContentStyle(DetailValueStyle())
                    .detailHeader(Text(verbatim: task.title))
                    .alert("Archive Task?", isPresented: $confirmArchiveTask) {
                        Button("Archive", role: .destructive) {
                            archiveTask(task)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Archiving mutes this task and any future updates for it on this device. The source and T3 conversations stay unchanged.")
                    }
                    .alert("Archive Conversation?", isPresented: $confirmArchiveThread) {
                        Button("Archive Conversation", role: .destructive) {
                            if let threadId = task.linkedThreadId {
                                organizeLinkedThread(threadId, action: .archive)
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This archives the linked conversation in T3 Code. Your local task decision stays on this device.")
                    }
            } else {
                ContentUnavailableView("Task Unavailable", systemImage: "checklist")
                    .background(AppTheme.canvas.ignoresSafeArea())
            }
        }
    }

    private func detailList(for task: RoutineTaskRecord) -> some View {
        let now = routineTasks.now()
        let routineTitle = chat.routineTitle(for: task)
        let primaryAction = TasksPresentation.primaryAction(for: task, chat: chat)
        let safeSourceURL = task.sourceURL.flatMap { RoutineTaskExtractor.validatedSourceURL($0.absoluteString) }
        let seedPreview = task.draftPrompt(language: language)
        let omittedFromLatest = TasksPresentation.omittedFromLatestCheck(
            task, in: routineTasks.activeReducerState
        )
        let staleProvenance = routineTasks.activeReducerState?.hasStaleOrUnavailableProvenance(for: task.identity) ?? false

        return List {
            // Summary & status section
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: task.title)
                        .font(.custom("Georgia", size: 22, relativeTo: .title3).weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                        .textSelection(.enabled)

                    if let summary = task.summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.body)
                            .foregroundStyle(AppTheme.ink)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 4)

                if task.isUpdated {
                    Label("Updated since your last decision", systemImage: "sparkles")
                        .foregroundStyle(AppTheme.accent)
                }
                if task.needsSourceCheck {
                    Label("Sources disagreed on the latest update. Check the original item or report.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if staleProvenance {
                    Label("The reporting routine is paused, unavailable, or changed since this task was last seen.", systemImage: "info.circle")
                        .foregroundStyle(AppTheme.supportingText)
                }
            }

            // Source, report, deadline, observation & action preview
            Section("Details") {
                LabeledContent("Source", value: TasksPresentation.sourceLabel(task.identity.source))
                LabeledContent("Routine", value: routineTitle)

                if let dueAt = task.dueAt {
                    let formatted = DateDisplay.taskDueDate(dueAt, language: language)
                    let value = dueAt.isOverdue(at: now)
                        ? "\(formatted) · \(L10n.string("Overdue", language: language))"
                        : formatted
                    LabeledContent("Deadline", value: value)
                } else {
                    LabeledContent("Deadline", value: L10n.string("None", language: language))
                }

                LabeledContent("Last observation", value: DateDisplay.timestamp(task.lastSeenAt, language: language))
                if omittedFromLatest {
                    Text("Not mentioned in the latest check. Omission never settles a task.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)
                }

                if let safeSourceURL {
                    TaskSourceButton(url: safeSourceURL)
                        .formControlTarget()
                }

                if !task.lastConfirmedSource.boundThreadId.isEmpty {
                    NavigationLink {
                        TaskReportView(
                            routinesStore: routinesStore,
                            chat: chat,
                            routineId: task.lastConfirmedSource.routineId,
                            routineTitle: routineTitle,
                            boundThreadId: task.lastConfirmedSource.boundThreadId,
                            runId: task.lastConfirmedSource.latestRunId,
                            language: language
                        )
                    } label: {
                        Label("View Report", systemImage: "doc.text")
                    }
                    .formControlTarget()
                }
            }

            // Action preview section
            Section("Action Preview") {
                LabeledContent("Action", value: TasksPresentation.actionLabel(task.action, language: language))
                if let seedPreview {
                    Text(verbatim: seedPreview)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)
                        .textSelection(.enabled)
                } else {
                    Text("No validated source reference is available. Opening Chat prepares a blank editable follow-up.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)
                }
            }

            // Conversation actions (separated from local task controls)
            conversationSection(for: task, primaryAction: primaryAction)

            // Device-local task controls (separated from T3 conversation actions)
            localControlsSection(for: task)
        }
    }

    @ViewBuilder
    private func conversationSection(
        for task: RoutineTaskRecord,
        primaryAction: RoutineTaskPrimaryAction
    ) -> some View {
        let linkedThreadId = task.linkedThreadId
        let canLaunchOrOpen = linkedThreadId != nil || task.triageState == .open || primaryAction == .checkDelivery

        Section {
            if canLaunchOrOpen {
                Button {
                    _ = chat.openRoutineTask(task)
                } label: {
                    Label(primaryAction.title(language: language), systemImage: primaryAction.systemImage)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .formControlTarget()
            } else {
                Text("Reopen this task to handle it in a new thread.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.supportingText)
            }

            if let threadId = linkedThreadId {
                let status = task.linkedThreadDisplayStatus ?? .statusUnavailable
                let statusLabel = routineTasks.linkedThreadStatusLabel(for: task.identity)
                    ?? L10n.string("Status unavailable", language: language)
                let isRefreshingStatus = routineTasks.isRefreshingLinkedThread(for: task.identity)
                let isOrganizing = chat.organizing.contains(threadId)

                LabeledContent("Conversation Status", value: statusLabel)

                if status == .statusUnavailable {
                    Button {
                        Task { _ = await routineTasks.retryLinkedThreadStatus(for: task.identity) }
                    } label: {
                        HStack {
                            Label("Retry Status", systemImage: "arrow.clockwise")
                            if isRefreshingStatus {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .formControlTarget()
                    .disabled(isRefreshingStatus)
                }

                if status != .statusUnavailable, let snapshot = task.linkedThreadSnapshot, !snapshot.archived {
                    if snapshot.settled {
                        Button {
                            organizeLinkedThread(threadId, action: .unsettle)
                        } label: {
                            Label("Reopen Conversation", systemImage: "arrow.uturn.backward")
                        }
                        .formControlTarget()
                        .disabled(isOrganizing)

                        if let serverId = connection.activeInstance?.id,
                           !routinesStore.isOutputThread(threadId, on: serverId) {
                            Button(role: .destructive) {
                                confirmArchiveThread = true
                            } label: {
                                Label("Archive Conversation", systemImage: "archivebox")
                            }
                            .formControlTarget()
                            .disabled(isOrganizing)
                        }
                    } else {
                        Button {
                            organizeLinkedThread(threadId, action: .settle)
                        } label: {
                            Label("Settle Conversation", systemImage: "checkmark.circle")
                        }
                        .formControlTarget()
                        .disabled(isOrganizing)
                    }
                }

                if let threadActionError {
                    Label(threadActionError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                }
            }
        } header: {
            Text(linkedThreadId != nil ? LocalizedStringKey("Linked Conversation") : LocalizedStringKey("Conversation"))
        } footer: {
            if linkedThreadId != nil {
                Text("Conversation actions update the linked thread in T3 Code.")
                    .foregroundStyle(AppTheme.supportingText)
            } else {
                Text("Opening Chat stages an editable draft. Only Send launches a conversation.")
                    .foregroundStyle(AppTheme.supportingText)
            }
        }
    }

    @ViewBuilder
    private func localControlsSection(for task: RoutineTaskRecord) -> some View {
        Section {
            if task.triageState == .open {
                Button {
                    settleTask(task)
                } label: {
                    Label("Settle Task", systemImage: "checkmark.circle")
                }
                .formControlTarget()
            } else if task.triageState == .settled {
                Button {
                    reopenTask(task)
                } label: {
                    Label("Reopen Task", systemImage: "arrow.uturn.backward")
                }
                .formControlTarget()
            }

            if chat.hasPendingTaskDelivery(for: task) {
                Text("Check delivery before archiving this task.")
                    .font(.footnote)
            } else {
                Button(role: .destructive) {
                    confirmArchiveTask = true
                } label: {
                    Label("Archive Task", systemImage: "archivebox")
                }
                .formControlTarget()
            }

            if let localActionError {
                Label(localActionError, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.primary)
            }
        } header: {
            Text("On This Device")
        } footer: {
            Text("Settling, reopening, and archiving tasks stay on this device and never modify the source or T3 conversations.")
                .foregroundStyle(AppTheme.supportingText)
        }
    }

    private func settleTask(_ task: RoutineTaskRecord) {
        localActionError = nil
        Task {
            do {
                _ = try await routineTasks.settle(identity: task.identity, displayedVersion: task.version)
            } catch {
                localActionError = error.localizedDescription
            }
        }
    }

    private func reopenTask(_ task: RoutineTaskRecord) {
        localActionError = nil
        Task {
            do {
                _ = try await routineTasks.reopen(identity: task.identity)
            } catch {
                localActionError = error.localizedDescription
            }
        }
    }

    private func archiveTask(_ task: RoutineTaskRecord) {
        localActionError = nil
        Task {
            do {
                _ = try await routineTasks.archive(identity: task.identity)
                if let onArchived { onArchived() } else { dismiss() }
            } catch {
                localActionError = error.localizedDescription
            }
        }
    }

    private func organizeLinkedThread(_ threadId: String, action: T3ThreadOrganizeAction) {
        threadActionError = nil
        Task {
            let result = await chat.organizeThread(threadId, action: action)
            if let message = result.errorMessage {
                threadActionError = message
            }
        }
    }
}

// MARK: - Task Originating Report View

struct TaskReportView: View {
    let routinesStore: RoutinesStore
    let chat: ChatStore
    let routineId: String
    let routineTitle: String
    let boundThreadId: String
    let runId: String
    let language: VoiceLanguage

    @State private var run: T3RoutineRun?
    @State private var loading = true
    @State private var loadFailed = false
    @State private var revision = UUID()

    var body: some View {
        List {
            Section {
                LabeledContent("Routine", value: routineTitle)
                LabeledContent("Run ID", value: run?.id ?? runId)
                if let start = DateDisplay.parseISO(run?.startedAt) {
                    LabeledContent("Started", value: DateDisplay.timestamp(start, language: language))
                }
                if let end = DateDisplay.parseISO(run?.completedAt) {
                    LabeledContent("Finished", value: DateDisplay.timestamp(end, language: language))
                }
            }

            Section("Report") {
                if loading {
                    InlineProgress(title: "Loading…")
                } else if loadFailed {
                    Label("Couldn’t load run history.", systemImage: "exclamationmark.triangle")
                    Button("Retry") { revision = UUID() }
                        .formControlTarget()
                } else if let run, let report = run.report {
                    let displayReport = RoutineTaskExtractor.displayText(from: report)
                    if run.isPreviousReport {
                        Text("Previous report").font(.headline)
                    }
                    if run.reportIsPartial {
                        Label("Partial report", systemImage: "text.append")
                    }
                    if !displayReport.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        MarkdownBlockView(text: displayReport)
                    } else {
                        Text("No readable report text available.")
                            .foregroundStyle(AppTheme.supportingText)
                    }
                } else {
                    Text("Report unavailable in recent history. Check the routine thread in Chat.")
                        .foregroundStyle(AppTheme.supportingText)
                }

                Button {
                    chat.openThreadInChat(boundThreadId)
                } label: {
                    Label("Open Routine Thread in Chat", systemImage: "bubble.left.and.bubble.right")
                }
                .formControlTarget()
            }
        }
        .labeledContentStyle(DetailValueStyle())
        .textSelection(.enabled)
        .detailHeader(Text("Routine Report"))
        .task(id: revision) {
            await loadReport()
        }
    }

    private func loadReport() async {
        loading = true
        loadFailed = false
        guard let routine = routinesStore.routines.first(where: { $0.id == routineId && $0.boundThreadId == boundThreadId }) else {
            run = nil
            loading = false
            return
        }
        do {
            let runs = try await routinesStore.routineRuns(routine)
            guard !Task.isCancelled else { return }
            run = TasksPresentation.report(for: runId, in: runs)
        } catch {
            guard !Task.isCancelled else { return }
            run = nil
            loadFailed = true
        }
        loading = false
    }
}
