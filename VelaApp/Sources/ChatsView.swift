import SwiftUI
import UIKit
import VelaCore

struct ModelMenu: View {
    let language: VoiceLanguage
    let capabilities: [T3ProviderCapability]
    let defaultLabel: String
    @Binding var selection: T3ModelSelection?

    private var activeProvider: T3ProviderCapability? {
        if let sel = selection,
           let match = capabilities.first(where: { $0.providerInstanceId == sel.instanceId }) {
            return match
        }
        return nil
    }

    private var activeModel: T3ModelCapability? {
        if let sel = selection, let provider = activeProvider,
           let match = provider.models.first(where: { $0.id == sel.model }) {
            return match
        }
        return nil
    }

    var body: some View {
        Menu {
            if let effort = activeModel?.effortOption, !effort.values.isEmpty {
                Picker("Effort", selection: Binding(
                    get: { selection?.effortValue ?? effort.defaultValue ?? effort.values[0] },
                    set: { value in
                        selection?.effortOptionId = effort.optionId
                        selection?.effortValue = value
                    }
                )) {
                    ForEach(effort.values, id: \.self) { value in
                        Text(Self.formatEffort(value)).tag(value)
                    }
                }
                Divider()
            }
            Button { selection = nil } label: {
                if selection == nil {
                    Label(defaultLabel, systemImage: "checkmark")
                } else {
                    Text(defaultLabel)
                }
            }
            ForEach(capabilities) { provider in
                Section(provider.displayName) {
                    ForEach(provider.models) { model in
                        Button {
                            let effort = model.effortOption
                            selection = T3ModelSelection(
                                provider: provider.driverKind,
                                instanceId: provider.providerInstanceId,
                                model: model.id,
                                effortOptionId: effort?.optionId,
                                effortValue: effort?.defaultValue ?? effort?.values.first
                            )
                        } label: {
                            if selection?.instanceId == provider.providerInstanceId && selection?.model == model.id {
                                Label(model.label, systemImage: "checkmark")
                            } else {
                                Text(model.label)
                            }
                        }
                    }
                }
            }
        } label: {
            Label {
                Text("Model and effort")
            } icon: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 20))
                    .overlay(alignment: .bottomTrailing) {
                        if selection != nil {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2.bold())
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(AppTheme.onAccent, AppTheme.accent)
                                .offset(x: 4, y: 4)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
        .accessibilityValue(selectedDescription)
        .help(Text("Model and effort, \(selectedDescription)"))
    }

    private var selectedDescription: String {
        if let prov = activeProvider, let mod = activeModel {
            return [prov.displayName, mod.label, selection?.effortValue.map(Self.formatEffort)]
                .compactMap { $0 }.joined(separator: ", ")
        }
        return selection == nil ? defaultLabel : L10n.string("Model unavailable", language: language)
    }

    static func formatEffort(_ value: String) -> String {
        switch value.lowercased() {
        case "xhigh": return "Extra High"
        case "ultrathink": return "Ultrathink"
        default: return value.capitalized
        }
    }
}

extension ChatStore {
    func attachmentBinding(for route: ChatRoute?) -> Binding<[T3Attachment]> {
        Binding(get: { route.flatMap { self.draftAttachments[$0] } ?? [] }, set: { files in
            guard let route, self.pending[route] == nil, self.pendingTaskLaunchReceipt(for: route) == nil else { return }
            self.draftAttachments[route] = files.isEmpty ? nil : files
        })
    }

    func modelBinding(for route: ChatRoute) -> Binding<T3ModelSelection?> {
        Binding(get: { self.modelSelection(for: route) }, set: { selection in
            guard self.pending[route] == nil, self.pendingTaskLaunchReceipt(for: route) == nil else { return }
            self.setModelSelection(selection, for: route)
        })
    }
}

/// Shared by the daily stream and individual threads.
struct AssistantComposerBar: View {
    let language: VoiceLanguage
    let placeholder: LocalizedStringKey
    let capabilities: [T3ProviderCapability]
    let defaultLabel: String
    @Binding var text: String
    @Binding var attachments: [T3Attachment]
    @State private var importing = false
    @Binding var selection: T3ModelSelection?
    let onSend: (String) -> Void
    let onVoiceTap: () -> Void
    var isFocused: FocusState<Bool>.Binding
    var sendPending = false
    var daybook = false

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasDraft: Bool {
        !attachments.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canChooseModel: Bool { !capabilities.isEmpty || selection != nil }

    var body: some View {
        VStack(spacing: 0) {
            if !attachments.isEmpty || importing {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { file in
                            AttachmentChip(file: file) { attachments.removeAll { $0.id == file.id } }
                        }
                        if importing { InlineProgress(title: "Adding attachments…") }
                    }
                    .padding(.horizontal, 8)
                }
                .scrollIndicators(.hidden)
                .padding(.vertical, 6)
            }
            if typeSize.isAccessibilitySize {
                input.disabled(sendPending)
            }
            HStack(alignment: .bottom, spacing: 4) {
                if isFocused.wrappedValue && (verticalSizeClass == .compact || typeSize.isAccessibilitySize) {
                    Button { isFocused.wrappedValue = false } label: {
                        Label("Hide Keyboard", systemImage: "keyboard.chevron.compact.down").pageIcon()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                AttachmentMenu(attachments: $attachments, importing: $importing,
                               daybook: daybook, hasModelOverride: selection != nil,
                               modelOptions: daybook && canChooseModel ? modelMenu.labelStyle(.titleAndIcon) : nil)
                    .disabled(sendPending)
                if typeSize.isAccessibilitySize {
                    Spacer()
                } else {
                    input.disabled(sendPending)
                }
                if !daybook && canChooseModel {
                    modelMenu
                        .frame(minWidth: 44, minHeight: 44)
                        .foregroundStyle(AppTheme.supportingText)
                        .disabled(sendPending)
                }
                Group {
                    if hasDraft {
                        Button {
                            let outgoing = text
                            isFocused.wrappedValue = false
                            onSend(outgoing)
                        } label: {
                            HStack(spacing: 6) {
                                if !typeSize.isAccessibilitySize { Text("Send") }
                                Image(systemName: "arrow.up")
                            }
                            .accessibilityLabel("Send")
                        }
                        .keyboardShortcut(.return, modifiers: .command)
                    } else {
                        Button {
                            isFocused.wrappedValue = false
                            onVoiceTap()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "waveform")
                                if !typeSize.isAccessibilitySize { Text("Voice") }
                            }
                            .accessibilityLabel("Voice Mode")
                        }
                    }
                }
                .buttonStyle(EmberActionStyle(expand: false))
                .fixedSize(horizontal: true, vertical: false)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: hasDraft)
                .disabled(sendPending || importing)
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .foregroundStyle(AppTheme.ink)
        .padding(6)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(isFocused.wrappedValue ? AppTheme.accent.opacity(0.65) : AppTheme.cardBorder, lineWidth: isFocused.wrappedValue ? 1.25 : 0.85)
        }
        .shadow(color: AppTheme.lightShadow, radius: 10, x: 0, y: 3)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, isFocused.wrappedValue ? 8 : 14)
        .frame(maxWidth: 740)
        .frame(maxWidth: .infinity)
    }

    private var modelMenu: some View {
        ModelMenu(language: language, capabilities: capabilities, defaultLabel: defaultLabel, selection: $selection)
    }

    private var input: some View {
        let lineCount = verticalSizeClass == .compact ? 1 : (typeSize.isAccessibilitySize ? 2 : 5)
        return TextField(placeholder, text: $text, prompt: Text(placeholder).foregroundColor(AppTheme.supportingText), axis: .vertical)
            .accessibilityLabel(placeholder)
            .lineLimit(1...lineCount)
            .focused(isFocused)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .onTapGesture { isFocused.wrappedValue = true }
    }
}

struct ChatThreadView: View {
    @Bindable var chat: ChatStore
    let connection: ConnectionStore
    let voice: VoiceCoordinator
    let route: ChatRoute
    @State private var confirmDiscard = false
    @State private var confirmAbandonTaskLaunch = false
    private var threadId: String? { route.destination.threadId }
    private var isDailyStream: Bool { route.destination == .today }
    private var isRoutineTask: Bool { route.destination.routineTaskId != nil }
    private var routineTask: RoutineTaskRecord? { chat.routineTask(for: route) }
    private var pendingTaskReceipt: RoutineTaskPendingLaunchReceipt? { chat.pendingTaskLaunchReceipt(for: route) }
    private var detail: T3ThreadDetail? {
        guard chat.chatRoute == route, chat.activeChatDetail?.threadId == threadId else { return nil }
        return chat.activeChatDetail
    }
    private var draft: Binding<String> {
        Binding(get: { chat.drafts[route] ?? "" }, set: { chat.drafts[route] = $0 })
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var reviewing: T3RunKey?
    @State private var nearBottom = true
    @State private var hasNewMessages = false
    @State private var loadingText: String?
    @State private var copiedMessageId: String?
    @FocusState private var isComposerFocused: Bool

    private var language: VoiceLanguage {
        connection.settings.language
    }

    private var messages: [T3ThreadMessage] { detail?.messages ?? [] }

    private var isThreadRunning: Bool {
        guard let status = detail?.status?.lowercased() else { return false }
        return ["preparing", "queued", "starting", "running"].contains(status)
    }

    private var isComposerDisabled: Bool {
        if chat.pending[route] != nil || pendingTaskReceipt != nil {
            return true
        }
        if threadId != nil && detail == nil {
            return true
        }
        if isRoutineTask {
            guard let task = routineTask else { return true }
            return task.linkedThreadId != nil
                || task.triageState != .open
                || chat.isRoutineTaskDraftStale(for: route)
        }
        return false
    }

    private var navigationTitleText: String {
        if isRoutineTask {
            return routineTask?.title ?? L10n.string("Task Follow-Up", language: language)
        }
        if let rawTitle = detail?.title, !rawTitle.isEmpty {
            return ThreadDisplay.title(for: rawTitle, language: language)
        }
        if let threadId {
            let item = chat.summary(for: threadId)
            return item.map { ThreadDisplay.title(for: $0.title, language: language) } ?? L10n.string("Conversation", language: language)
        }
        if isDailyStream {
            return ThreadDisplay.title(for: route.dailyTitle, language: language)
        }
        return L10n.string("New Thread", language: language)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if isRoutineTask {
                        routineTaskContent
                    } else {
                        if detail?.earlierPosition != nil {
                            Button(chat.isLoadingEarlier ? LocalizedStringKey("Loading…") : LocalizedStringKey("Load earlier messages")) {
                                Task { await chat.loadChat(route, older: true) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .disabled(chat.isLoadingEarlier)
                            .frame(maxWidth: .infinity)
                        }
                        if let error = chat.chatError {
                            FeedNotice(message: Text(verbatim: error)) {
                                Task { await chat.loadChat(route) }
                            }
                        } else if chat.isLoadingChat && messages.isEmpty {
                            InlineProgress(title: "Loading messages…").formControlTarget()
                        } else if messages.isEmpty && chat.pending[route] == nil && (threadId == nil || (detail != nil && !isThreadRunning)) {
                            emptyState
                        }
                        ForEach(messages, id: \.stableID) { msg in
                            messageRow(msg)
                            if !msg.isAssistant, let detail,
                               let key = chat.runKey(for: msg.runId, detail: detail),
                               !messages.contains(where: { $0.isAssistant && $0.runId == msg.runId }),
                               messages.last(where: { !$0.isAssistant && $0.runId == msg.runId })?.stableID == msg.stableID {
                                requestStatus(key)
                            }
                        }
                        if let id = detail?.threadId, let thread = chat.assistantThreads.first(where: { $0.id == id }),
                           let request = chat.daybookRequest(for: thread) {
                            DaybookQuestion(chat: chat, request: request) { reviewing = request.key }
                                .id(request.requestID)
                        }
                        if let review = chat.pendingReview, review.key.threadId == threadId,
                           let state = chat.runStates[review.key], !state.approvals.isEmpty {
                            ApprovalReview(state: state, defaultMode: connection.activeInstance?.defaultRuntimeMode)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .velaCard(cornerRadius: 16)
                        }
                        if let outgoing = chat.pending[route] {
                            pendingRow(outgoing)
                        }
                        if let detail, let id = detail.activeRunId ?? detail.latestRunId,
                           !messages.contains(where: { $0.runId == id }),
                           let key = chat.runKey(for: id, detail: detail) {
                            requestStatus(key)
                        } else if isThreadRunning &&
                                    (detail?.projectId == nil || detail?.latestRunId == nil) {
                            Label("Activity unavailable",
                                  systemImage: "info.circle").font(.footnote)
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                        .onAppear { nearBottom = true; hasNewMessages = false }
                        .onDisappear { nearBottom = false }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: 740)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: threadId.flatMap { chat.daybookRequests[$0] }) { _, request in
                if request != nil && nearBottom { proxy.scrollTo("end", anchor: .bottom) }
            }
            .task(id: chat.pendingReview) {
                guard let review = chat.pendingReview, review.key.threadId == threadId else { return }
                await chat.previewPendingReview(review)
                if nearBottom { proxy.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: messages.last?.stableID, initial: true) { previous, _ in
                if nearBottom || previous == nil {
                    proxy.scrollTo("end", anchor: .bottom)
                } else {
                    hasNewMessages = true
                }
            }
            .onChange(of: chat.pending[route]?.id) { _, id in
                if id != nil { proxy.scrollTo("end", anchor: .bottom) }
            }
            .overlay(alignment: .bottomTrailing) {
                if hasNewMessages {
                    Button("Jump to latest", systemImage: "arrow.down") {
                        withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("end", anchor: .bottom) }
                    }
                    .primaryControl()
                    .controlSize(.large)
                    .padding()
                }
            }
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .sheet(item: $reviewing) { key in
            RunActivityView(chat: chat, connection: connection, key: key)
        }
        .bottomControlBar {
            AssistantComposerBar(
                language: language,
                placeholder: "Message…",
                capabilities: connection.providerCapabilities,
                defaultLabel: chat.modelDefaultLabel,
                text: draft,
                attachments: chat.attachmentBinding(for: route),
                selection: chat.modelBinding(for: route),
                onSend: { chat.submit($0, to: route) },
                onVoiceTap: { voice.openVoiceMode(destination: isRoutineTask ? .today : route.destination) },
                isFocused: $isComposerFocused,
                sendPending: chat.pending[route] != nil || pendingTaskReceipt != nil
            )
            .id(route)
            .disabled(isComposerDisabled)
        }
        .onDisappear {
            isComposerFocused = false
        }
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { threadOptions }
        }
        .onAppear {
            if isRoutineTask {
                chat.prepareRoutineTaskRoute(route)
            } else {
                // Resizing can replace the navigation stack mid-load. The store
                // invalidates outstanding requests when the route changes.
                Task {
                    await chat.loadChat(route)
                    await chat.resolveSummary(for: route)
                }
            }
        }
    }

    @ViewBuilder private var routineTaskContent: some View {
        if let task = routineTask {
            routineTaskContextCard(task)
            if let linkedThreadId = task.linkedThreadId {
                VStack(alignment: .leading, spacing: 10) {
                    Label("This task already has a linked conversation.", systemImage: "bubble.left.and.bubble.right")
                        .font(.subheadline)
                    Button("Open Thread") {
                        chat.openThreadInChat(linkedThreadId)
                    }
                    .primaryControl()
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16))
            } else if pendingTaskReceipt != nil || chat.pending[route] != nil {
                routineTaskRecoveryCard
            } else {
                if chat.isRoutineTaskDraftStale(for: route) {
                    staleDraftBanner
                }
                if let error = chat.routineTaskErrors[route] {
                    FeedNotice(message: Text(verbatim: error), actionTitle: "Dismiss") {
                        chat.routineTaskErrors[route] = nil
                    }
                }
            }
        } else {
            FeedEmptyState(
                title: Text("Task Unavailable"),
                guidance: Text("This task is not available in the active workspace.")
            )
        }
    }

    private func routineTaskContextCard(_ task: RoutineTaskRecord) -> some View {
        let safeSourceURL = task.sourceURL.flatMap { RoutineTaskExtractor.validatedSourceURL($0.absoluteString) }
        let canReset = task.linkedThreadId == nil
            && task.triageState == .open
            && pendingTaskReceipt == nil
            && chat.pending[route] == nil
        let hasValidatedSeed = task.draftPrompt(language: language) != nil
        let sourceLabel = TasksPresentation.sourceLabel(task.identity.source)

        return VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: task.title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(AppTheme.ink)
                .textSelection(.enabled)

            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Source", value: sourceLabel)
                LabeledContent("Routine", value: chat.routineTitle(for: task))
                if let dueAt = task.dueAt {
                    let formattedDue = DateDisplay.taskDueDate(dueAt, language: language)
                    let dueLabel = dueAt.isOverdue(at: Date())
                        ? "\(formattedDue) · \(L10n.string("Overdue", language: language))"
                        : formattedDue
                    LabeledContent("Deadline", value: dueLabel)
                }
            }
            .labeledContentStyle(DetailValueStyle())
            .font(.subheadline)

            if let summary = task.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.body)
                    .foregroundStyle(AppTheme.ink)
                    .textSelection(.enabled)
            }

            if !hasValidatedSeed {
                VStack(alignment: .leading, spacing: 8) {
                    Label("No validated source reference is available for this task. Write a custom follow-up or review the routine report.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)
                    if !task.lastConfirmedSource.boundThreadId.isEmpty {
                        Button("View Report") {
                            chat.openThreadInChat(task.lastConfirmedSource.boundThreadId)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                }
            }

            let actionsLayout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 10))
            if safeSourceURL != nil || canReset {
                actionsLayout {
                    if let safeSourceURL {
                        TaskSourceButton(url: safeSourceURL)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                    }
                    if canReset {
                        Button {
                            chat.resetRoutineTaskPrompt(for: route)
                        } label: {
                            Label("Reset Prompt", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .velaCard(cornerRadius: 18)
    }

    private var staleDraftBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Task updated", systemImage: "exclamationmark.circle")
                .font(.headline)
            Text("This task changed since you started this draft. Review the updated details before sending.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.supportingText)
            let actionsLayout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 10))
            actionsLayout {
                Button("Keep My Draft") {
                    chat.keepRoutineTaskDraft(for: route)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                Button("Reset Prompt") {
                    chat.resetRoutineTaskPrompt(for: route)
                }
                .primaryControl()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .velaCard(cornerRadius: 16, fill: AppTheme.surface)
    }

    @ViewBuilder private var routineTaskRecoveryCard: some View {
        let outgoing = chat.pending[route]
        let isChecking = chat.isCheckingPendingTaskLaunch(route)
        let isAbandoning = chat.isAbandoningPendingTaskLaunch(route)
        let isSendingInFlight = outgoing != nil && outgoing?.error == nil && !isChecking

        VStack(alignment: .leading, spacing: 12) {
            if let outgoing {
                ForEach(outgoing.attachments) { file in
                    Label(file.name, systemImage: file.isImage ? "photo" : "doc").font(.footnote)
                }
                if !outgoing.text.isEmpty {
                    Text(outgoing.text)
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                }
            }

            if isSendingInFlight {
                InlineProgress(title: "Sending…")
            } else {
                Text("Delivery unconfirmed")
                    .font(.headline)
                if outgoing == nil {
                    Text("The original draft is unavailable after restarting. Check whether T3 Code created the conversation before starting over.")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.supportingText)
                }
                if let notice = chat.routineTaskRecoveryNotices[route] ?? outgoing?.error {
                    Label(notice, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                }
                if isChecking {
                    InlineProgress(title: "Checking delivery…")
                }

                let actionsLayout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 8))
                actionsLayout {
                    Button("Check Again") {
                        Task { await chat.checkPendingTaskLaunch(for: route) }
                    }
                    .disabled(isChecking || isAbandoning)

                    if outgoing?.routineTask?.receiptPersisted == true {
                        Button("Retry") {
                            chat.retry(route)
                        }
                        .disabled(isChecking || isAbandoning)
                    }

                    Button("Review Chat") {
                        chat.reviewChatForPendingLaunch()
                    }
                    .disabled(isAbandoning)

                    Button("Abandon", role: .destructive) {
                        confirmAbandonTaskLaunch = true
                    }
                    .disabled(isChecking || isAbandoning)
                    .confirmationDialog(
                        "Abandon pending launch?",
                        isPresented: $confirmAbandonTaskLaunch,
                        titleVisibility: .visible
                    ) {
                        Button("Abandon & Edit", role: .destructive) {
                            Task {
                                await chat.abandonPendingTaskLaunch(for: route, editAfterAbandon: true)
                                isComposerFocused = true
                            }
                        }
                        Button("Abandon", role: .destructive) {
                            Task { await chat.abandonPendingTaskLaunch(for: route, editAfterAbandon: false) }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("If T3 Code already accepted the earlier request, starting a new thread may create a duplicate conversation. Review Chat first if you are unsure.")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.subtleFill, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var threadOptions: some View {
        if let tid = threadId, detail != nil, let summary = chat.summary(for: tid) {
            let isSettled = summary.settled
            let isPinned = summary.pinned
            Menu {
                Button {
                    Task {
                        await chat.organizeThread(tid, action: isSettled ? .unsettle : .settle)
                    }
                } label: {
                    Label(
                        isSettled ? LocalizedStringKey("Reopen") : LocalizedStringKey("Settle"),
                        systemImage: isSettled ? "arrow.uturn.backward" : "checkmark.circle"
                    )
                }
                Button {
                    Task {
                        await chat.organizeThread(tid, action: isPinned ? .unpin : .pin)
                    }
                } label: {
                    Label(isPinned ? LocalizedStringKey("Unpin") : LocalizedStringKey("Pin"), systemImage: isPinned ? "pin.slash" : "pin")
                }
                if chat.canArchiveThread(summary) {
                    Divider()
                    Button(role: .destructive) {
                        Task {
                            await chat.organizeThread(tid, action: .archive)
                        }
                    } label: {
                        Label("Archive", systemImage: "archivebox")
                    }
                }
            } label: {
                Label("Thread options", systemImage: "ellipsis")
            }
            .disabled(chat.organizing.contains(tid))
        }
    }

    private func pendingRow(_ outgoing: PendingSend) -> some View {
        VStack(alignment: .trailing, spacing: 10) {
            ForEach(outgoing.attachments) { file in
                Label(file.name, systemImage: file.isImage ? "photo" : "doc").font(.footnote)
            }
            if !outgoing.text.isEmpty {
                Text(outgoing.text)
                    .textSelection(.enabled)
                    .padding(12)
                    .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16))
            }
            if let error = outgoing.error {
                Text(outgoing.uncertain ? LocalizedStringKey("Delivery unconfirmed") : LocalizedStringKey("Message not sent"))
                    .font(.headline)
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.primary).font(.footnote)
                let retryLayout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .trailing))
                    : AnyLayout(HStackLayout())
                retryLayout {
                    Button("Edit") {
                        chat.resolveUnsent(route, edit: true)
                        isComposerFocused = true
                    }
                    Button("Retry") { chat.retry(route) }
                    Button("Discard", role: .destructive) { confirmDiscard = true }
                        .confirmationDialog("Discard this unsent message?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                            Button("Discard", role: .destructive) { chat.resolveUnsent(route, edit: false) }
                        }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else {
                InlineProgress(title: "Sending…")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var emptyState: some View {
        FeedEmptyState(title: threadId == nil ? Text(verbatim: navigationTitleText) : Text("No Messages"),
                       guidance: Text("Type a message or tap the waveform to talk."))
    }

    @ViewBuilder private func requestStatus(_ key: T3RunKey) -> some View {
        // Older hosts can omit the run ID on a reply. Avoid suggesting it failed
        // while keeping live controls available for any known active run.
        if chat.runStates[key]?.progress.phase != .unknown ||
            !messages.contains(where: { $0.isAssistant && $0.runId == nil }) {
            RunStatusButton(chat: chat, connection: connection, key: key)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func loadText(_ message: T3ThreadMessage, id: String, copy: Bool) {
        loadingText = id
        Task {
            defer { if loadingText == id { loadingText = nil } }
            do {
                let text = try await chat.fullMessage(message, route: route)
                if copy {
                    UIPasteboard.general.string = RoutineTaskExtractor.displayText(from: text)
                    copiedMessageId = id
                    try? await Task.sleep(for: .seconds(1.5))
                    if copiedMessageId == id { copiedMessageId = nil }
                }
            } catch {
                if chat.chatRoute == route { chat.chatError = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func expandMessage(_ message: T3ThreadMessage, id: String) -> some View {
        if message.isTruncated {
            Button(loadingText == id ? LocalizedStringKey("Loading…") : LocalizedStringKey("Show full message")) {
                loadText(message, id: id, copy: false)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(loadingText != nil)
        }
    }

    private func assistantHeader(_ message: T3ThreadMessage) -> some View {
        let key = detail.flatMap { chat.runKey(for: message.runId, detail: $0) }
        let state = key.flatMap { chat.runStates[$0] }
        let last = messages.last { $0.isAssistant && $0.runId == message.runId }?.stableID == message.stableID
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 8) {
                EmberOrbView(size: 24)
                Text(verbatim: "Vela").font(.headline).foregroundStyle(AppTheme.ink)
            }
            if !typeSize.isAccessibilitySize { Spacer() }
            if last, let key, let state, state.showsReplyActivity {
                RunStatusButton(chat: chat, connection: connection, key: key)
            } else if let date = DateDisplay.parseISO(message.createdAt) {
                Text(date, style: .time)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AppTheme.supportingText)
            }
        }
        .contextMenu {
            if let key, state != nil {
                Button("Activity", systemImage: "list.bullet") { reviewing = key }
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ msg: T3ThreadMessage) -> some View {
        let isUser = msg.role.lowercased().contains("user")
        let playbackId = "\(route.serverID):\(threadId ?? ""):\(msg.stableID)"
        let isPlaying = voice.playingMessageId == playbackId && voice.speechEngine.isSpeaking
        let isCopied = copiedMessageId == playbackId

        if isUser {
            HStack {
                Spacer(minLength: typeSize.isAccessibilitySize ? 0 : 48)
                VStack(alignment: .trailing) {
                    let promptText = VoiceCommandRouter.displayPrompt(msg.text)
                    ForEach(Array((msg.attachmentNames ?? []).enumerated()), id: \.offset) { _, name in
                        Label(name, systemImage: "paperclip").font(.footnote)
                    }
                    if msg.text.isEmpty && (msg.attachmentNames ?? []).isEmpty {
                        Label("Attachments", systemImage: "paperclip").font(.footnote)
                    }
                    if !promptText.isEmpty {
                        Text(promptText)
                            .accessibilityLabel(Text("You, \(promptText)"))
                            .font(.body)
                            .foregroundStyle(AppTheme.ink)
                            .textSelection(.enabled)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(AppTheme.userBubble, in: UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 18, bottomTrailingRadius: 6, topTrailingRadius: 18, style: .continuous))
                            .overlay {
                                UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 18, bottomTrailingRadius: 6, topTrailingRadius: 18, style: .continuous)
                                    .strokeBorder(AppTheme.cardBorder, lineWidth: 0.75)
                            }
                    }
                    expandMessage(msg, id: playbackId)
                }
            }
        } else {
            let displayText = RoutineTaskExtractor.displayText(from: msg.text)
            VStack(alignment: .leading, spacing: 8) {
                if msg.isAssistant { assistantHeader(msg) }
                if displayText.isEmpty {
                    Text("No reply available.").foregroundStyle(AppTheme.supportingText)
                } else {
                    MarkdownBlockView(text: displayText)

                    let actions = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 16))
                    actions {
                        Button {
                            voice.toggleSpeakMessage(id: playbackId, text: displayText)
                        } label: {
                            Label(isPlaying ? LocalizedStringKey("Stop") : LocalizedStringKey("Listen"), systemImage: isPlaying ? "stop.fill" : "speaker.wave.2")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(isPlaying ? AppTheme.accent : AppTheme.supportingText)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            loadText(msg, id: playbackId, copy: true)
                        } label: {
                            Label(isCopied ? LocalizedStringKey("Copied") : LocalizedStringKey("Copy"), systemImage: isCopied ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(isCopied ? AppTheme.accent : AppTheme.supportingText)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                    }
                }
                expandMessage(msg, id: playbackId)
            }
            .padding(.horizontal, 4)
        }
    }
}
