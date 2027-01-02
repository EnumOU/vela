import SwiftUI
import VelaCore

struct RunStatusButton: View {
    let chat: ChatStore
    let connection: ConnectionStore
    let key: T3RunKey
    @State private var presented: T3RunKey?

    private var tint: Color {
        guard let state = chat.runStates[key] else { return AppTheme.supportingText }
        if !state.approvals.isEmpty { return AppTheme.attention }
        switch state.progress.phase {
        case .running, .accepted, .complete, .replied: return AppTheme.running
        case .awaitingInput: return AppTheme.attention
        case .failed, .interrupted: return AppTheme.destructive
        case .unknown: return AppTheme.supportingText
        }
    }

    var body: some View {
        Button {
            presented = key
        } label: {
            HStack(spacing: 6) {
                if let state = chat.runStates[key], let count = state.activity?.items.count, count > 0,
                   [.replied, .complete, .unknown, .accepted].contains(state.progress.phase) {
                    let et = connection.settings.language == .estonian
                    Label(et ? "\(count) " + (count == 1 ? "samm" : "sammu")
                             : "\(count) " + (count == 1 ? "step" : "steps"), systemImage: "list.bullet")
                        .foregroundStyle(AppTheme.supportingText)
                } else {
                    RunLabel(state: chat.runStates[key])
                }
                Image(systemName: "chevron.forward").font(.caption2.bold()).accessibilityHidden(true)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .formControlTarget()
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows activity for this request")
        .sheet(item: $presented) { selected in
            RunActivityView(chat: chat, connection: connection, key: selected)
        }
    }
}

private struct RunLabel: View {
    let state: RunState?

    var body: some View {
        let (name, symbol) = status
        Label(name, systemImage: symbol)
    }

    private var status: (LocalizedStringKey, String) {
        guard let progress = state?.progress else { return ("Status unavailable", "questionmark.circle") }
        if progress.isStale { return ("Status out of date", "clock.badge.exclamationmark") }
        if state?.approvals.isEmpty == false { return ("Approval needed", "hand.raised") }
        switch progress.phase {
        case .accepted: return ("Accepted", "clock")
        case .running: return ("Running", "gearshape")
        case .awaitingInput: return ("Needs input", "bubble.left.and.exclamationmark.bubble.right")
        case .interrupted: return ("Interrupted", "stop.circle")
        case .failed: return ("Failed", "exclamationmark.triangle")
        case .replied: return ("Reply available", "bubble.left")
        case .complete: return ("Complete", "checkmark.circle")
        case .unknown: return ("Status unknown", "questionmark.circle")
        }
    }
}

struct ApprovalReview: View {
    let state: RunState
    let defaultMode: T3RuntimeMode?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Approval needed", systemImage: "hand.raised")
                .font(.headline).foregroundStyle(AppTheme.attention)
            ForEach(state.approvals) { item in
                if let prompt = item.approvalText {
                    Text(verbatim: prompt).textSelection(.enabled)
                } else {
                    Text("Approval request")
                }
            }
            if let mode = state.activity?.runtimeMode {
                ThreadRuntimeMode(mode: mode, defaultMode: defaultMode)
            }
            Text("Approve or decline in T3 Code. Vela can only display this request.")
                .font(.callout).foregroundStyle(AppTheme.supportingText)
            if let link = state.activity?.link {
                Link("Review in T3 Code", destination: link)
                    .buttonStyle(.borderedProminent).tint(AppTheme.accent)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ThreadRuntimeMode: View {
    let mode: T3RuntimeMode
    let defaultMode: T3RuntimeMode?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Thread mode") {
                Text(LocalizedStringKey(mode.displayName))
            }
            if let defaultMode, defaultMode != mode {
                LabeledContent("New thread mode") {
                    Text(LocalizedStringKey(defaultMode.displayName))
                }
                .foregroundStyle(AppTheme.supportingText)
            }
        }
        .font(.subheadline)
        .labeledContentStyle(DetailValueStyle())
    }
}

struct RunActivityView: View {
    let chat: ChatStore
    let connection: ConnectionStore
    let key: T3RunKey
    @Environment(\.scenePhase) private var scenePhase
    @State private var instruction = ""
    @State private var confirmingStop = false
    @State private var checked = false

    private var canControl: Bool {
        guard checked, scenePhase == .active, let state = chat.runStates[key],
              !state.busy, !state.progress.isStale, !state.progress.isTerminal,
              state.progress.phase != .unknown, state.activity?.activeRunId == key.runId else { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            List {
                if let state = chat.runStates[key] {
                    if !state.approvals.isEmpty {
                        Section {
                            ApprovalReview(state: state, defaultMode: connection.activeInstance?.defaultRuntimeMode)
                        }
                    }
                    Section {
                        if state.approvals.isEmpty {
                            RunLabel(state: state).font(.headline)
                            if let mode = state.activity?.runtimeMode {
                                ThreadRuntimeMode(mode: mode, defaultMode: connection.activeInstance?.defaultRuntimeMode)
                            }
                        }
                        if let request = state.request {
                            Text(verbatim: request).textSelection(.enabled)
                        } else {
                            Text("Request text unavailable")
                                .foregroundStyle(AppTheme.supportingText)
                        }
                        if let notice = state.notice {
                            Text(verbatim: notice).font(.callout.weight(.medium))
                        }
                        if state.busy { ProgressView("Working…") }
                    } header: {
                        Text("Request").foregroundStyle(AppTheme.supportingText)
                    }
                    if !state.progress.isTerminal {
                        pending(state.progress)
                        controls
                    }
                    steps(state.activity)
                    if state.approvals.isEmpty, let link = state.activity?.link {
                        Link("Open thread in T3 Code", destination: link)
                    }
                } else if checked {
                    Text("Request unavailable")
                } else {
                    ProgressView("Loading…")
                }
            }
            .listSectionSpacing(.compact)
            .scrollDismissesKeyboard(.interactively)
            .detailHeader(Text("Activity"), close: true)
            .refreshable {
                await chat.refreshRun(key)
            }
            .task(id: scenePhase) {
                checked = false
                guard scenePhase == .active else {
                    chat.stopObservingActivityRun(key)
                    return
                }
                chat.startObservingActivityRun(key)
                await chat.refreshRun(key)
                guard !Task.isCancelled else { return }
                checked = true
            }
            .onDisappear {
                chat.stopObservingActivityRun(key)
            }
        }
    }

    @ViewBuilder
    private func pending(_ progress: T3RunProgress) -> some View {
        let ids = progress.pendingQuestionRequestIds
        Section {
            if let count = progress.pendingWorkCount {
                Text("Background tasks pending: \(count)")
            } else {
                Text("Background task count unknown")
            }
            if let count = progress.pendingRequestCount {
                Text("Requests pending: \(count)")
            } else {
                Text("Pending request count unknown")
            }
            if !progress.isTerminal {
                ForEach(ids.indices, id: \.self) { index in
                    let id = ids[index]
                    if chat.runStates[key]?.submittedQuestionID == id {
                        Label("Answer submitted.", systemImage: "checkmark.circle")
                    } else if let question = chat.runStates[key]?.question, question.id == id {
                        RunQuestionForm(question: question) { answers in
                            guard canControl else { return }
                            Task { await chat.answer(key, question: question, answers: answers) }
                        }
                        .id(id)
                        .disabled(!canControl)
                    } else {
                        Button("Review question \(index + 1)") {
                            Task { await chat.loadQuestion(key, requestID: id) }
                        }
                        .disabled(!canControl)
                    }
                }
            }
            if chat.runStates[key]?.approvals.isEmpty == true,
               (progress.pendingRequestCount ?? 0) > ids.count {
                Text("Review permissions in T3 Code.")
                    .font(.callout).foregroundStyle(AppTheme.supportingText)
            }
        } header: {
            Text("Pending").foregroundStyle(AppTheme.supportingText)
        }
    }

    private var controls: some View {
        Section {
            if chat.runStates[key]?.canSteer == true {
                TextField("Additional instructions", text: $instruction, axis: .vertical)
                Button("Send instructions") {
                    guard canControl else { return }
                    let message = instruction
                    Task {
                        await chat.control(key, action: .steer(message))
                        let outcome = chat.runStates[key]?.lastOutcome
                        if instruction == message, outcome == .steered || outcome == .queued { instruction = "" }
                    }
                }
                .disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Text("Use T3 Code to redirect this run.")
            }
            Button("Stop run", role: .destructive) { confirmingStop = true }
                .disabled(chat.runStates[key]?.canInterrupt != true)
                .confirmationDialog("Stop this run?",
                                    isPresented: $confirmingStop, titleVisibility: .visible) {
                    Button("Stop run", role: .destructive) {
                        guard canControl else { return }
                        Task { await chat.control(key, action: .interrupt) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Changes already made will remain in place.")
                }
        } header: {
            Text("Run controls").foregroundStyle(AppTheme.supportingText)
        }
        .disabled(!canControl)
    }

    @ViewBuilder
    private func steps(_ activity: T3RunActivity?) -> some View {
        let items = activity?.items ?? []
        Section {
            if activity == nil || activity?.coverage == .unavailable {
                Text("Activity unavailable")
            } else if activity?.coverage == .complete && items.isEmpty {
                Text("No steps were recorded for this run.")
            } else if activity?.coverage == .partial {
                Label("Some steps may be missing.",
                      systemImage: "exclamationmark.triangle")
            }
            ForEach(items) { item in
                NavigationLink {
                    RunStepDetail(connection: connection, key: key, item: item, threadLink: activity?.link)
                        .id(connection.workspaceEpoch)
                } label: {
                    RunStepRow(item: item)
                }
            }
        } header: {
            StepHeader(items: items)
        }
    }
}

private struct StepHeader: View {
    let items: [T3ActivityItem]

    var body: some View {
        let failed = items.filter(\.hasFailed).count
        let running = items.filter { $0.status == "running" && !$0.hasFailed }.count
        HStack {
            Text("Steps")
            Spacer()
            if !items.isEmpty && failed == 0 && items.allSatisfy({ $0.status == "completed" }) {
                Label("\(items.count) completed", systemImage: "checkmark.circle")
                    .font(.footnote.weight(.medium)).foregroundStyle(AppTheme.running)
            } else {
                if failed > 0 {
                    Text("\(failed) failed").font(.footnote.bold()).foregroundStyle(AppTheme.destructive)
                }
                if running > 0 {
                    Text("\(running) running").font(.footnote.weight(.medium)).foregroundStyle(AppTheme.accent)
                }
            }
        }
        .foregroundStyle(AppTheme.supportingText)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RunStepRow: View {
    let item: T3ActivityItem

    private var symbol: String {
        if item.hasFailed { return "exclamationmark.circle" }
        switch item.type {
        case "command_execution", "command": return "terminal"
        case "web_search", "file_search": return "magnifyingglass"
        case "file_change": return "doc.text"
        case "checkpoint": return "checkmark.circle"
        case "approval_request": return "hand.raised"
        case "question", "user_input_request": return "questionmark.bubble"
        case "plan", "proposed_plan", "todo_list": return "checklist"
        case "tool_call", "dynamic_tool", "tool", "tool_result", "mcp_tool_call": return "wrench.and.screwdriver"
        default: return "list.bullet"
        }
    }

    private var tint: Color {
        if item.hasFailed { return AppTheme.destructive }
        return item.type == "checkpoint" && item.status == "completed" ? AppTheme.running : AppTheme.accent
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if item.status == "running" && !item.hasFailed {
                    ProgressView().tint(tint)
                } else {
                    Image(systemName: symbol).font(.title3).foregroundStyle(tint)
                }
            }
            .frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                heading.font(.body.weight(.medium)).lineLimit(2)
                metadata.font(.footnote).foregroundStyle(AppTheme.supportingText)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(item.status == "completed" && !item.hasFailed ? Text(item.statusLabel) : Text(verbatim: ""))
    }

    private var heading: Text {
        if let summary = item.preview?.summary { return Text(verbatim: summary) }
        if item.type == "checkpoint", item.status == "completed" { return Text("Checkpoint saved") }
        return Text(item.stepTitle)
    }

    private var source: Text? {
        if let tool = item.preview?.toolName { return Text(verbatim: tool).font(.footnote.monospaced()) }
        return item.preview?.summary != nil ? Text(item.stepTitle) : nil
    }

    @ViewBuilder private var metadata: some View {
        if let source, let timing {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    source
                    Text(verbatim: "·")
                    timing
                }.fixedSize()
                VStack(alignment: .leading, spacing: 3) {
                    source.lineLimit(2).truncationMode(.middle)
                    timing
                }
            }
        } else {
            (source ?? timing)?.lineLimit(2).truncationMode(.middle)
        }
    }

    private var timing: Text? {
        let time = DateDisplay.parseISO(item.preview?.updatedAt).map {
            Text($0, format: .dateTime.hour().minute().second()).monospacedDigit()
        }
        guard item.hasFailed || item.status != "completed" else { return time }
        let status = (item.hasFailed ? Text("Failed") : Text(item.statusLabel)).bold().foregroundColor(tint)
        if let time { return Text("\(status) · \(time)") }
        return status
    }
}

private struct RunQuestionForm: View {
    let question: T3PendingQuestion
    let submit: ([String: String]) -> Void
    @State private var answers: [String: String] = [:]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(question.prompts) { prompt in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: prompt.text).font(.headline)
                    if typeSize.isAccessibilitySize || prompt.optionDescriptions.contains(where: { !$0.isEmpty }) {
                        options(prompt, horizontal: false)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            options(prompt, horizontal: true)
                            options(prompt, horizontal: false)
                        }
                    }
                    if prompt.allowsCustomAnswer {
                        TextField("Your answer", text: Binding(
                            get: { answers[prompt.id] ?? "" },
                            set: { answers[prompt.id] = $0 }
                        ), axis: .vertical)
                        .accessibilityLabel(prompt.text)
                        .formControlTarget()
                    }
                }
            }
            Button("Submit answer") { submit(answers) }
                .buttonStyle(EmberActionStyle())
                .disabled(!question.prompts.allSatisfy {
                    !(answers[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })
        }
        .onChange(of: question) { answers = [:] }
    }

    private func options(_ prompt: T3PendingQuestion.Prompt, horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            ForEach(prompt.options.indices, id: \.self) { index in
                let option = prompt.options[index]
                let selected = answers[prompt.id] == option
                Button {
                    answers[prompt.id] = option
                } label: {
                    VStack(spacing: 4) {
                        HStack(spacing: 6) {
                            if selected { Image(systemName: "checkmark") }
                            Text(verbatim: option)
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? AppTheme.accent : AppTheme.ink)
                        let detail = prompt.optionDescriptions[index]
                        if !detail.isEmpty {
                            Text(verbatim: detail).font(.callout).foregroundStyle(AppTheme.supportingText)
                        }
                    }
                    .fixedSize(horizontal: horizontal, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(selected ? AppTheme.accentSoft : AppTheme.surfaceSubtle,
                                in: RoundedRectangle(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(selected ? AppTheme.accent : .clear))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

private extension T3ActivityItem {
    var hasFailed: Bool { status == "failed" || type == "error" }

    var stepTitle: LocalizedStringKey {
        type == "file_change" ? "File change" : LocalizedStringKey(title)
    }

    var statusLabel: LocalizedStringKey {
        switch status {
        case "idle": return "Idle"
        case "pending": return "Pending"
        case "running": return "Running"
        case "waiting": return "Waiting"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        case "interrupted": return "Interrupted"
        default: return "Status unknown"
        }
    }
}

private struct RunStepDetail: View {
    let connection: ConnectionStore
    let key: T3RunKey
    let item: T3ActivityItem
    let threadLink: URL?
    @State private var detail: T3ActivityDetail?
    @State private var failed = false
    @State private var loading = false
    @State private var revision = UUID()

    var body: some View {
        List {
            Section {
                if let title = detail?.title {
                    Text(verbatim: title).font(.headline).textSelection(.enabled)
                }
                LabeledContent("Status") { Text((detail?.item ?? item).statusLabel) }
                if let date = DateDisplay.parseISO(detail?.updatedAt) {
                    LabeledContent("Updated") {
                        Text(verbatim: DateDisplay.timestamp(date, language: connection.settings.language))
                    }
                }
            }
            .labeledContentStyle(DetailValueStyle())

            if failed {
                Section {
                    Text("Couldn’t load step details.")
                    Button("Retry") { revision = UUID() }
                }
            } else if let detail {
                ForEach(detail.sections.indices, id: \.self) { index in
                    let section = detail.sections[index]
                    Section {
                        Text(verbatim: section.text)
                            .font(font(for: section.kind))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    } header: {
                        Text(heading(for: section.kind)).foregroundStyle(AppTheme.supportingText)
                    }
                }
                if detail.isTruncated {
                    Label("Only part of this step is shown.", systemImage: "exclamationmark.triangle")
                } else if detail.sections.isEmpty && detail.title == nil {
                    Text("T3 Code provided no further details for this step.")
                        .foregroundStyle(AppTheme.supportingText)
                }
            } else {
                ProgressView("Loading…")
            }
            Section {
                if let url = item.evidenceURL {
                    Link("View evidence", destination: url)
                }
                if let threadLink {
                    Link("Open thread in T3 Code", destination: threadLink)
                }
            }
        }
        .listSectionSpacing(.compact)
        .detailHeader(Text(item.stepTitle))
        .task(id: revision) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        failed = false
        guard let instance = connection.activeInstance, instance.id == key.serverID else {
            failed = true
            return
        }
        let epoch = connection.workspaceEpoch
        let result = try? await connection.mcpClient(for: instance).readActivityDetail(for: item, in: key)
        guard !Task.isCancelled, epoch == connection.workspaceEpoch else { return }
        detail = result
        failed = result == nil
    }

    private func heading(for kind: T3ActivityDetail.Section.Kind) -> LocalizedStringKey {
        switch kind {
        case .details: "Details"
        case .command: "Command"
        case .input: "Input"
        case .output: "Output"
        case .queries: "Search terms"
        case .results: "Results"
        }
    }

    private func font(for kind: T3ActivityDetail.Section.Kind) -> Font {
        switch kind {
        case .command, .input, .output: .system(.callout, design: .monospaced)
        case .details where item.type == "file_change": .system(.callout, design: .monospaced)
        default: .body
        }
    }
}
