import SwiftUI
import VelaCore

struct ChatFeedView: View {
    let controller: VoiceSessionController
    @Binding var showSettings: Bool

    private var connection: ConnectionStore { controller.connection }
    private var chat: ChatStore { controller.chat }
    private var voice: VoiceCoordinator { controller.voice }

    private var dailyDraftRoute: ChatRoute? { chat.todayRoute }

    private var draftMessage: Binding<String> {
        Binding(get: { dailyDraftRoute.flatMap { chat.drafts[$0] } ?? "" }, set: { text in
            if let dailyDraftRoute { chat.drafts[dailyDraftRoute] = text }
        })
    }
    @Environment(\.edition) private var edition
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searchPresented = false
    @FocusState private var searchFocused: Bool
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var stopping: T3ThreadSummary?
    @State private var reviewing: T3RunKey?
    @State private var searchText: String = ""
    @State private var showSettledThreads = false
    @State private var isConnecting: Bool = false
    @State private var connectError: String?
    @FocusState private var isComposerFocused: Bool

    private var language: VoiceLanguage {
        connection.settings.language
    }

    @State private var searchRevision = 0

    private struct SearchRequest: Equatable {
        let term: String
        let revision: Int
    }

    private var searchRequest: SearchRequest {
        SearchRequest(term: searchText.trimmingCharacters(in: .whitespacesAndNewlines), revision: searchRevision)
    }

    private var usesSplitView: Bool {
        widthClass == .regular && heightClass == .regular
    }

    var body: some View {
        @Bindable var bindableChat = chat
        let isConnected = connection.isActiveInstanceConnected
        Group {
            if usesSplitView && isConnected {
                NavigationSplitView(columnVisibility: $columns) {
                    feed(isConnected: isConnected)
                        .navigationSplitViewColumnWidth(min: 290, ideal: 350, max: 480)
                } detail: {
                    Group {
                        if let route = chat.chatRoute {
                            ChatThreadView(chat: chat, connection: connection, voice: voice, route: route).id(route)
                        } else {
                            ContentUnavailableView {
                                Label("Select a Thread", systemImage: "bubble.left.and.bubble.right")
                            } description: {
                                Text("Choose a conversation or send a message to Today.")
                            } actions: {
                                Button("Open Today") { chat.openTodayStream() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.large)
                            }
                            .background(AppTheme.canvas.ignoresSafeArea())
                            .toolbar(.visible, for: .navigationBar)
                            .bottomControlBar { dailyComposer }
                        }
                    }
                    .toolbar {
                        // The masthead hides the sidebar's navigation bar. Once
                        // collapsed, the system supplies Show Sidebar in detail.
                        if columns != .detailOnly {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Hide Chat List", systemImage: "sidebar.left") {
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
                    feed(isConnected: isConnected)
                        .navigationDestination(item: $bindableChat.chatRoute) { route in
                            ChatThreadView(chat: chat, connection: connection, voice: voice, route: route).id(route)
                        }
                }
            }
        }
        .sheet(item: $reviewing, onDismiss: {
            Task { await controller.refreshWorkspace(silent: true) }
        }) { key in
            RunActivityView(chat: chat, connection: connection, key: key)
        }
        .confirmationDialog("Stop this run?", isPresented: Binding(
            get: { stopping != nil }, set: { if !$0 { stopping = nil } }
        ), titleVisibility: .visible, presenting: stopping) { thread in
            Button("Stop run", role: .destructive) {
                Task { await chat.stopThread(thread) }
            }
        } message: { _ in
            Text("Changes already made will remain in place.")
        }
        .onChange(of: showSettings) { _, isOpen in
            if isOpen { dismissKeyboard() }
        }
        .onChange(of: controller.selectedTab) { _, _ in dismissKeyboard() }
        .onChange(of: connection.activeInstanceId) { _, _ in
            stopping = nil
            reviewing = nil
            endSearch()
            connectError = nil
        }
    }

    private func feed(isConnected: Bool) -> some View {
        Group {
            if isConnected {
                connectedFeed
                    .bottomControlBar {
                        if !usesSplitView && !searchPresented { dailyComposer }
                    }
            } else {
                ScrollView {
                    EditionCover(language: language)
                    disconnectedView
                }
            }
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .pageHeader {
            if searchPresented && isConnected {
                searchBar
            } else {
                EditionMasthead(compact: isComposerFocused && !usesSplitView) {
                    if isConnected && chat.isRefreshingWorkspace {
                        ProgressView().controlSize(.small).accessibilityLabel("Refreshing threads")
                    }
                    if isConnected {
                        Button {
                            isComposerFocused = false
                            searchPresented = true
                        } label: {
                            Label("Search threads", systemImage: "magnifyingglass").pageIcon()
                        }
                        .keyboardShortcut("f", modifiers: .command)
                        Button {
                            dismissKeyboard()
                            chat.startNewChat()
                        } label: {
                            Label("New Thread", systemImage: "square.and.pencil").pageIcon()
                        }
                        .keyboardShortcut("n", modifiers: .command)
                    }
                    Button {
                        dismissKeyboard()
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape").pageIcon()
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("Search threads", text: $searchText)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onAppear { searchFocused = true }
            Button("Cancel") { endSearch() }
                .formControlTarget()
                .foregroundStyle(AppTheme.accent)
                .keyboardShortcut(.cancelAction)
        }
        .frame(minHeight: 56)
        .overlay(alignment: .bottom) { Divider() }
        .padding(.horizontal, 22)
    }

    private func endSearch() {
        searchFocused = false
        searchPresented = false
        searchText = ""
    }

    private var disconnectedView: some View {
        let active = connection.activeInstance
        let isSignedOut = active.map { connection.isInstanceSignedOut($0) } ?? false
        return ContentUnavailableView {
            Label {
                if let instance = active {
                    if isSignedOut {
                        Text("Signed out of \(instance.name)")
                    } else {
                        Text("Connect to \(instance.name)")
                    }
                } else {
                    Text("Welcome to Vela")
                }
            } icon: {
                EmptyView()
            }
        } description: {
            if let instance = active {
                if isSignedOut {
                    Text("Your session expired. Reconnect to continue.")
                } else {
                    Text(instance.baseURLString)
                }
            } else {
                Text("Add your T3 Code server to start chatting.")
            }
            if let connectError {
                Label(connectError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.primary)
            }
        } actions: {
            if let instance = active, instance.authMode == .oauth {
                Button {
                    connectActiveInstance(instance)
                } label: {
                    if isConnecting {
                        ProgressView("Connecting…")
                    } else {
                        Text(isSignedOut ? LocalizedStringKey("Reconnect") : LocalizedStringKey("Connect"))
                    }
                }
                .disabled(isConnecting)
                .primaryControl()
            } else if active == nil {
                Button("Connect T3 Code") { connection.startConnection() }
                    .primaryControl()
            } else {
                Button("Open Settings") { showSettings = true }
                    .primaryControl()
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

    // MARK: - Connected Feed

    private var sidebarSelection: Binding<ConversationDestination?>? {
        guard usesSplitView else { return nil }
        return Binding(
            get: { chat.chatRoute?.destination },
            set: { destination in
                guard let destination, let server = connection.activeInstance else { return }
                chat.chatRoute = destination == .today ? chat.todayRoute : ChatRoute(serverID: server.id, destination: destination)
            }
        )
    }

    private var connectedFeed: some View {
        List(selection: sidebarSelection) {
            if let notice = chat.runControlFeedback {
                FeedNotice(message: Text(verbatim: notice), symbol: "info.circle", actionTitle: "Dismiss") {
                    chat.runControlFeedback = nil
                }
                .feedRow()
            }
            if let error = chat.workspaceError {
                FeedNotice(message: Text(verbatim: error)) {
                    Task { await controller.refreshWorkspace() }
                }
                .feedRow()
            }

            if !searchRequest.term.isEmpty {
                searchRows(for: searchRequest.term)
            } else {
                ForEach(chat.earlierDailyDrafts, id: \.self) { route in
                    Button {
                        chat.chatRoute = route
                    } label: {
                        Label("Unsent · \(ThreadDisplay.title(for: route.dailyTitle, language: language))", systemImage: "pencil")
                            .font(.system(.body, design: .serif))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(AppTheme.canvas)
                }
                todayStreamCard
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(AppTheme.canvas)

                if let confirmation = chat.daybookConfirmation {
                    FeedNotice(message: Text(verbatim: confirmation), symbol: "checkmark.circle.fill", actionTitle: "Dismiss") {
                        chat.daybookConfirmation = nil
                    }
                    .feedRow()
                    .task(id: confirmation) {
                        try? await Task.sleep(for: .seconds(6))
                        guard !Task.isCancelled, chat.daybookConfirmation == confirmation else { return }
                        chat.daybookConfirmation = nil
                    }
                }

                let groups = DaybookSections(threads: chat.assistantThreads, todayID: chat.todayDailyStreamThread?.id,
                                              now: chat.dailyNow())
                if !groups.attention.isEmpty {
                    let hasQuestions = groups.attention.allSatisfy { chat.daybookRequest(for: $0) != nil }
                    daybookHeading(hasQuestions ? "Needs a reply" : "Needs attention",
                                   accent: true, listen: groups.attention)
                    ForEach(groups.attention) { thread in
                        readyRow(thread)
                    }
                }
                if !groups.running.isEmpty {
                    daybookHeading("In Progress")
                    ForEach(groups.running) { thread in
                        runningRow(thread)
                    }
                }
                if !groups.pinned.isEmpty {
                    daybookHeading("Pinned", listen: groups.pinned)
                    ForEach(groups.pinned) { thread in
                        conversationRow(thread)
                    }
                }
                if !groups.replies.isEmpty {
                    daybookHeading("Replies", listen: groups.replies)
                    ForEach(groups.replies) { thread in
                        readyRow(thread)
                    }
                }
                if !groups.recent.isEmpty {
                    daybookHeading("Recent")
                    ForEach(groups.recent) { thread in
                        conversationRow(thread)
                    }
                }

                let settled = groups.settled
                if !settled.isEmpty {
                    settledHeader(count: settled.count)
                    if showSettledThreads {
                        ForEach(settled) { thread in
                            conversationRow(thread, inSettledSection: true)
                                .overlay(alignment: .top) {
                                    if thread.id != settled.first?.id {
                                        Divider().padding(.leading, 30)
                                    }
                                }
                                .listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 22))
                                .listRowSeparator(.hidden)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .foregroundStyle(AppTheme.ink)
        .scrollDismissesKeyboard(.interactively)
        .task(id: searchRequest) { await chat.searchThreads(searchRequest.term) }
        .refreshable {
            await controller.refreshWorkspace()
        }
    }

    private var dailyComposer: some View {
        @Bindable var bindableChat = chat
        return VStack(spacing: 0) {
            AssistantComposerBar(
                language: language,
                placeholder: "Ask in Today…",
                capabilities: connection.providerCapabilities,
                defaultLabel: chat.modelDefaultLabel,
                text: draftMessage,
                attachments: chat.attachmentBinding(for: dailyDraftRoute),
                selection: $bindableChat.composerModelSelection,
                onSend: { text in
                    if let dailyDraftRoute { chat.submit(text, to: dailyDraftRoute) }
                },
                onVoiceTap: { voice.openVoiceMode(destination: .today) },
                isFocused: $isComposerFocused,
                sendPending: dailyDraftRoute.flatMap { chat.pending[$0] } != nil,
                daybook: true
            )
            .id(dailyDraftRoute)
            if let dailyDraftRoute, let outgoing = chat.pending[dailyDraftRoute] {
                Button(outgoing.error == nil ? LocalizedStringKey("Sending…")
                       : LocalizedStringKey("Review Unsent Message")) {
                    chat.openTodayStream()
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    private func dismissKeyboard() {
        isComposerFocused = false
        searchFocused = false
        if searchPresented && !usesSplitView { endSearch() }
    }

    // MARK: - Rows

    private var todayStreamCard: some View {
        let stream = chat.todayDailyStreamThread
        let request = stream.flatMap { chat.daybookRequest(for: $0) }
        let preview = stream.flatMap { chat.threadReplyPreviews[$0.id] }
        let previewText = preview.map(FeedPreview.text).flatMap { $0.isEmpty ? nil : $0 }
        let isRunning = stream?.isActive == true && stream?.needsAction == false

        return VStack(spacing: 0) {
            if !isComposerFocused || usesSplitView {
                Button {
                    dismissKeyboard()
                    chat.openTodayStream()
                } label: {
                    EditionCover(language: language, daybook: true)
                        .contentShape(Rectangle())
                }
                .accessibilityHint("Open Today")
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Button {
                        dismissKeyboard()
                        chat.openTodayStream()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            threadHeading {
                                HStack(spacing: 7) {
                                    Text("Today").font(.custom("Georgia-Bold", size: 23, relativeTo: .title2))
                                    Image(systemName: "chevron.forward")
                                        .font(.footnote.weight(.semibold))
                                        .accessibilityHidden(true)
                                }
                                .foregroundStyle(AppTheme.ink)
                                if isRunning {
                                    ProgressView().controlSize(.small)
                                    Text("Working…").font(.caption).foregroundStyle(AppTheme.supportingText)
                                }
                            }
                            if let stream, request == nil { attentionLabel(stream) }
                            if request == nil, stream?.needsAction != true {
                                if let previewText {
                                    Text(verbatim: previewText)
                                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                                } else if stream == nil {
                                    Text("Start today's conversation below.")
                                }
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.supportingText)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .multilineTextAlignment(.leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let stream, let preview, previewText != nil {
                        listenButton(for: stream, preview: preview, prominent: true)
                    }
                }
                if let request {
                    DaybookQuestion(chat: chat, request: request) { reviewing = request.key }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
            .overlay(alignment: .bottom) { Divider() }
            .padding(.horizontal, 20)
        }
        .tag(chat.todayDestination)
    }

    private func runningStatus(_ status: String?) -> LocalizedStringKey {
        switch status?.lowercased() {
        case "preparing": return "Preparing"
        case "queued": return "Queued"
        case "starting": return "Starting"
        default: return "Running"
        }
    }

    private func runningRow(_ thread: T3ThreadSummary) -> some View {
        HStack(spacing: 6) {
            Button {
                dismissKeyboard()
                chat.openThreadInChat(thread.id)
            } label: {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small).tint(AppTheme.settledCheck)
                        .accessibilityHidden(true)
                    threadHeading {
                        Text(ThreadDisplay.title(for: thread.title, language: language))
                            .font(.custom("Georgia", size: 19, relativeTo: .headline))
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                        Text(runningStatus(thread.status))
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.settledCheck)
                            .layoutPriority(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                stopping = thread
            } label: {
                Image(systemName: "stop.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .foregroundStyle(AppTheme.supportingText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Stop \(thread.title)"))
        }
        .padding(.vertical, 4)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 10))
        .listRowBackground(AppTheme.canvas)
        .listRowSeparator(.hidden)
        .tag(ConversationDestination.thread(thread.id))
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                stopping = thread
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
        }
    }

    private var threadHeading: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
    }

    private func listenButton(for thread: T3ThreadSummary, preview: String, prominent: Bool = false) -> some View {
        let isPlaying = voice.playingMessageId == thread.id && voice.speechEngine.isSpeaking
        let title = ThreadDisplay.title(for: thread.title, language: language)
        return Button {
            voice.toggleSpeakMessage(id: thread.id, text: voice.briefingText(for: thread, preview: preview))
        } label: {
            Image(systemName: isPlaying ? "stop.fill" : (prominent ? "play.fill" : "speaker.wave.2"))
                .font(.body)
                .foregroundStyle(prominent ? AppTheme.onAccent : AppTheme.accent)
                .frame(width: 44, height: 44)
                .background(prominent ? AppTheme.accent : Color.clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying
            ? Text("Stop playing \(title)")
            : Text("Listen to \(title)"))
    }

    @ViewBuilder private func attentionLabel(_ thread: T3ThreadSummary) -> some View {
        if thread.needsAction {
            let failed = thread.status?.lowercased() == "failed"
            Label(failed ? LocalizedStringKey("Failed") : LocalizedStringKey("Needs input"),
                  systemImage: failed ? "exclamationmark.triangle" : "questionmark.bubble")
                .font(.subheadline.weight(.medium))
        }
    }

    @ViewBuilder private func searchRows(for term: String) -> some View {
        let snapshot = chat.searchSnapshot(for: term)
        HStack(spacing: 12) {
            Text("Results").feedHeading()
            headingRule
            switch snapshot.phase {
            case .waiting, .failed:
                EmptyView()
            case .searching:
                ProgressView()
                    .controlSize(.small)
                    .tint(AppTheme.accent)
                    .accessibilityLabel("Searching…")
            case .complete:
                headingCount(snapshot.threads.count)
                    .accessibilityLabel(Text("Results"))
                    .accessibilityValue(Text(snapshot.threads.count, format: .number))
            }
        }
        .frame(minHeight: 50)
        .feedRow()

        ForEach(snapshot.threads) { thread in
            conversationRow(thread)
        }
        if snapshot.phase == .failed {
            FeedNotice(message: snapshot.threads.isEmpty
                       ? Text("Couldn’t search threads.")
                       : Text("Showing local matches only.")) {
                searchRevision += 1
            }
            .feedRow()
        } else if snapshot.phase == .complete && snapshot.threads.isEmpty {
            FeedEmptyState(title: Text("No threads found for “\(term)”"),
                           guidance: Text("Try a different name or phrase."))
                .feedRow()
        }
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
                showSettledThreads.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                Text("Settled").feedHeading()
                headingRule
                headingCount(count).accessibilityHidden(true)
                Image(systemName: showSettledThreads ? "chevron.down" : "chevron.forward")
                    .font(.caption.weight(.semibold))
            }
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settled")
        .accessibilityValue(showSettledThreads ? Text("Expanded, \(count)") : Text("Collapsed, \(count)"))
        .accessibilityAddTraits(.isHeader)
        .listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 22))
        .listRowSeparator(.hidden, edges: .bottom)
        .listRowBackground(AppTheme.canvas)
    }

    private func daybookHeading(_ title: LocalizedStringKey, accent: Bool = false,
                                listen: [T3ThreadSummary] = []) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.monospaced().weight(.semibold))
                .textCase(.uppercase)
                .tracking(1.2)
                .foregroundStyle(accent ? AppTheme.accent : AppTheme.ink)
                .accessibilityAddTraits(.isHeader)
                .layoutPriority(1)
            headingRule
            if listen.count > 1 {
                let playing = voice.playingMessageId == "briefing" && voice.speechEngine.isSpeaking
                Button {
                    if playing {
                        voice.toggleSpeakMessage(id: "briefing", text: "")
                    } else {
                        Task { await voice.playAttentionBriefings(listen) }
                    }
                } label: {
                    Label(playing ? LocalizedStringKey("Stop") : LocalizedStringKey("Play All"),
                          systemImage: playing ? "stop.fill" : "play.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
            }
        }
        .frame(minHeight: 32)
        .padding(.top, 4)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .listRowBackground(AppTheme.canvas)
        .listRowSeparator(.hidden)
    }

    private func replyTime(_ thread: T3ThreadSummary) -> String? {
        if let date = DateDisplay.parseISO(thread.updatedAt), Calendar.current.isDate(date, inSameDayAs: edition.day) {
            return date.formatted(.dateTime.hour().minute().locale(Locale(identifier: language.rawValue)))
        }
        return DateDisplay.relativeString(from: thread.updatedAt, language: language)
    }

    private func readyRow(_ thread: T3ThreadSummary) -> some View {
        let request = chat.daybookRequest(for: thread)
        let preview = chat.threadReplyPreviews[thread.id]
        let previewText = preview.map(FeedPreview.text).flatMap { $0.isEmpty ? nil : $0 }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    dismissKeyboard()
                    chat.openThreadInChat(thread.id)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        threadHeading {
                            Text(ThreadDisplay.title(for: thread.title, language: language))
                                .font(.custom("Georgia", size: 21, relativeTo: .title3))
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                            if let time = replyTime(thread) {
                                Text(time)
                                    .font(.footnote)
                                    .foregroundStyle(AppTheme.supportingText)
                                    .layoutPriority(1)
                            }
                            if request != nil && previewText == nil && !typeSize.isAccessibilitySize {
                                Image(systemName: "chevron.forward")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(AppTheme.supportingText)
                                    .accessibilityHidden(true)
                            }
                        }
                        if request == nil {
                            attentionLabel(thread)
                            if let previewText, thread.status?.lowercased() != "failed" {
                                Text(verbatim: previewText)
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.supportingText)
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if let preview, previewText != nil {
                    listenButton(for: thread, preview: preview)
                }
            }
            if let request {
                DaybookQuestion(chat: chat, request: request) { reviewing = request.key }
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
        .listRowBackground(AppTheme.canvas)
        .listRowSeparator(.hidden)
        .modifier(ThreadSwipeActions(chat: chat, connection: connection, thread: thread))
    }

    private func conversationRow(_ thread: T3ThreadSummary, inSettledSection: Bool = false) -> some View {
        HStack(spacing: 8) {
            Button {
                dismissKeyboard()
                chat.openThreadInChat(thread.id)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if inSettledSection {
                        Image(systemName: "checkmark")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.settledCheck)
                            .frame(width: 18)
                            .accessibilityHidden(true)
                    }
                    conversationSummary(thread, inSettledSection: inSettledSection)
                }
                .padding(.vertical, inSettledSection ? 12 : 8)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if thread.pinned, !thread.settled, let preview = chat.threadReplyPreviews[thread.id],
               !FeedPreview.text(preview).isEmpty {
                listenButton(for: thread, preview: preview)
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .listRowBackground(AppTheme.canvas)
        .listRowSeparator(.hidden)
        .modifier(ThreadSwipeActions(chat: chat, connection: connection, thread: thread))
    }

    private func conversationSummary(_ thread: T3ThreadSummary, inSettledSection: Bool) -> some View {
        let titleColor = thread.settled && !inSettledSection ? AppTheme.supportingText : AppTheme.ink
        let previewLines: Int? = typeSize.isAccessibilitySize ? nil : (inSettledSection || thread.pinned ? 1 : 2)
        return VStack(alignment: .leading, spacing: 3) {
            threadHeading {
                if thread.pinned {
                    Image(systemName: "pin")
                        .font(.body)
                        .rotationEffect(.degrees(38))
                        .foregroundStyle(AppTheme.supportingText)
                        .accessibilityLabel("Pinned")
                } else if thread.settled && !inSettledSection {
                    Image(systemName: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(AppTheme.supportingText)
                        .accessibilityLabel("Settled")
                }
                Text(ThreadDisplay.title(for: thread.title, language: language))
                    .font(.custom("Georgia", size: 19, relativeTo: .body))
                    .foregroundStyle(titleColor.opacity(inSettledSection ? 0.84 : 1))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 6) }
                if let time = DateDisplay.relativeString(from: thread.updatedAt, language: language) {
                    Text(time)
                        .font(.caption)
                        .foregroundStyle(AppTheme.supportingText)
                        .layoutPriority(1)
                }
            }
            if let preview = chat.threadReplyPreviews[thread.id] {
                let previewText = FeedPreview.text(preview)
                if !previewText.isEmpty {
                    Text(previewText)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.supportingText)
                        .lineLimit(previewLines)
                        .multilineTextAlignment(.leading)
                }
            }
        }
    }
}

private struct DaybookQuestion: View {
    let chat: ChatStore
    let request: DaybookRequest
    let review: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let state = chat.runStates[request.key]
        // If a different request is still loading, retry as soon as the run is free.
        let blocked = state?.busy == true && state?.loadingQuestionID != request.requestID
        VStack(alignment: .leading, spacing: 10) {
            if state?.unconfirmedQuestionID != request.requestID,
               let question = state?.question, question.requestId == request.requestID,
               let prompt = question.daybookPrompt {
                Text(verbatim: prompt.text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if typeSize.isAccessibilitySize || prompt.optionDescriptions.contains(where: { !$0.isEmpty }) {
                    buttons(for: question, prompt: prompt, horizontal: false)
                } else {
                    ViewThatFits(in: .horizontal) {
                        buttons(for: question, prompt: prompt, horizontal: true)
                        buttons(for: question, prompt: prompt, horizontal: false)
                    }
                }
            } else if state?.busy == true {
                InlineProgress(title: "Loading…").formControlTarget()
            } else {
                Button("Review in Activity", systemImage: "questionmark.bubble", action: review)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.accent)
                    .buttonStyle(.plain)
                    .formControlTarget()
            }
        }
        .disabled(scenePhase != .active || state?.busy != false)
        .task(id: blocked ? nil : request) {
            guard !blocked, state?.question?.requestId != request.requestID,
                  state?.unconfirmedQuestionID != request.requestID else { return }
            await chat.loadQuestion(request.key, requestID: request.requestID)
        }
    }

    private func buttons(for question: T3PendingQuestion, prompt: T3PendingQuestion.Prompt,
                         horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            ForEach(prompt.options.indices, id: \.self) { index in
                let option = prompt.options[index]
                let detail = prompt.optionDescriptions[index]
                Button {
                    Task { await chat.answerFromDaybook(request, question: question, option: option) }
                } label: {
                    VStack(spacing: 3) {
                        Text(verbatim: option)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                        if !detail.isEmpty {
                            Text(verbatim: detail)
                                .font(.footnote)
                                .foregroundStyle(AppTheme.supportingText)
                        }
                    }
                    .fixedSize(horizontal: horizontal, vertical: true)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(AppTheme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 22))
                    .overlay {
                        RoundedRectangle(cornerRadius: 22).strokeBorder(AppTheme.accent.opacity(0.35))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Sends this answer")
            }
            if prompt.allowsCustomAnswer {
                Button(action: review) {
                    if horizontal {
                        Label("Your answer", systemImage: "square.and.pencil").pageIcon()
                    } else {
                        Label("Your answer", systemImage: "square.and.pencil").formControlTarget()
                    }
                }
                .foregroundStyle(AppTheme.accent)
                .buttonStyle(.plain)
            }
        }
    }
}

private struct ThreadSwipeActions: ViewModifier {
    let chat: ChatStore
    let connection: ConnectionStore
    let thread: T3ThreadSummary

    func body(content: Content) -> some View {
        content
            .tag(ConversationDestination.thread(thread.id))
            .swipeActions(edge: .leading) {
                Button {
                    Task {
                        await chat.organizeThread(thread.id, action: thread.pinned ? .unpin : .pin)
                    }
                } label: {
                    Label(thread.pinned ? LocalizedStringKey("Unpin") : LocalizedStringKey("Pin"),
                          systemImage: thread.pinned ? "pin.slash" : "pin")
                }
                .tint(.orange)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: !thread.settled) {
                if thread.settled {
                    if chat.canArchiveThread(thread) {
                        Button(role: .destructive) {
                            Task {
                                await chat.organizeThread(thread.id, action: .archive)
                            }
                        } label: {
                            Label("Archive", systemImage: "archivebox")
                        }
                    }

                    Button {
                        Task {
                            await chat.organizeThread(thread.id, action: .unsettle)
                        }
                    } label: {
                        Label("Reopen", systemImage: "arrow.uturn.backward")
                    }
                    .tint(.orange)
                } else {
                    Button {
                        Task {
                            await chat.organizeThread(thread.id, action: .settle)
                        }
                    } label: {
                        Label("Settle", systemImage: "checkmark.circle")
                    }
                    .tint(AppTheme.accent)
                }
            }
    }
}
