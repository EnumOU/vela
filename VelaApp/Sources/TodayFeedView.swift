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
                        .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 480)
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
                    VStack(spacing: 20) {
                        EmberOrbView(size: 56)
                            .padding(.top, 28)
                        CompanionGreeting(language: language, showDateEyebrow: false, centered: true)
                        disconnectedView
                    }
                    .padding(.horizontal, 20)
                    .frame(maxWidth: 520)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .pageHeader {
            if searchPresented && isConnected {
                searchBar
            } else {
                VelaTopBar(compact: isComposerFocused && !usesSplitView) {
                    if isConnected && chat.isRefreshingWorkspace {
                        ProgressView()
                            .controlSize(.small)
                            .tint(AppTheme.accent)
                            .padding(.trailing, 4)
                            .accessibilityLabel("Refreshing threads")
                    }
                    if isConnected {
                        Button {
                            isComposerFocused = false
                            searchPresented = true
                        } label: {
                            Label("Search threads", systemImage: "magnifyingglass").toolbarGlyph()
                        }
                        .keyboardShortcut("f", modifiers: .command)
                        Button {
                            dismissKeyboard()
                            chat.startNewChat()
                        } label: {
                            Label("New Thread", systemImage: "square.and.pencil").toolbarGlyph()
                        }
                        .keyboardShortcut("n", modifiers: .command)
                    }
                    Button {
                        dismissKeyboard()
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape").toolbarGlyph()
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.supportingText)
                    .accessibilityHidden(true)
                TextField("Search threads", text: $searchText)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onAppear { searchFocused = true }
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(AppTheme.supportingText)
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(AppTheme.cardBorder, lineWidth: 0.75)
            }

            Button("Cancel") { endSearch() }
                .font(.subheadline.weight(.medium))
                .formControlTarget()
                .foregroundStyle(AppTheme.accent)
                .keyboardShortcut(.cancelAction)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .frame(maxWidth: 740)
    }

    private func endSearch() {
        searchFocused = false
        searchPresented = false
        searchText = ""
    }

    private var disconnectedView: some View {
        let active = connection.activeInstance
        let isSignedOut = active.map { connection.isInstanceSignedOut($0) } ?? false
        return VStack(spacing: 14) {
            VStack(spacing: 6) {
                Group {
                    if let instance = active {
                        if isSignedOut {
                            Text("Signed out of \(instance.name)")
                        } else {
                            Text("Connect to \(instance.name)")
                        }
                    } else {
                        Text("Welcome to Vela")
                    }
                }
                .font(.headline)
                .foregroundStyle(AppTheme.ink)

                Group {
                    if let instance = active {
                        if isSignedOut {
                            Text("Your session expired. Reconnect to continue.")
                        } else {
                            Text(instance.baseURLString)
                        }
                    } else {
                        Text("Add your T3 Code server to start chatting.")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(AppTheme.supportingText)

                if let connectError {
                    Label(connectError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.destructive)
                        .padding(.top, 4)
                }
            }
            .multilineTextAlignment(.center)

            if let instance = active, instance.authMode == .oauth {
                Button {
                    connectActiveInstance(instance)
                } label: {
                    if isConnecting {
                        ProgressView("Connecting…")
                    } else {
                        Text(isSignedOut ? LocalizedStringKey("Reconnect") : LocalizedStringKey("Connect"))
                            .frame(maxWidth: .infinity)
                    }
                }
                .disabled(isConnecting)
                .primaryControl()
            } else if active == nil {
                Button {
                    connection.startConnection()
                } label: {
                    Text("Connect T3 Code").frame(maxWidth: .infinity)
                }
                .primaryControl()
            } else {
                Button {
                    showSettings = true
                } label: {
                    Text("Open Settings").frame(maxWidth: .infinity)
                }
                .primaryControl()
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .velaCard(cornerRadius: 20)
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
            } else if searchPresented {
                Text(verbatim: language == .estonian ? "Kõik vestlused" : "All threads")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .feedRow()
                ForEach(chat.assistantThreads) { thread in
                    conversationRow(thread)
                }
            } else {
                ForEach(chat.earlierDailyDrafts, id: \.self) { route in
                    Button {
                        chat.chatRoute = route
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "pencil")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.accent)
                            Text("Unsent · \(ThreadDisplay.title(for: route.dailyTitle, language: language))")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.ink)
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.supportingText)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .velaCard(cornerRadius: 14, shadow: false)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .feedRow()
                }

                todayStreamCard
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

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
                if groups.attention.count > 1 {
                    daybookHeading("Needs attention", tint: AppTheme.attention,
                                   count: groups.attention.count, listen: groups.attention)
                }
                ForEach(groups.attention) { thread in
                    readyRow(thread)
                }
                ForEach(groups.running) { thread in
                    runningRow(thread)
                }
                let threads = groups.pinned + groups.replies + groups.recent
                if !threads.isEmpty {
                    recentHeader(threads)
                    ForEach(threads) { thread in
                        conversationRow(thread)
                    }
                }

                let settled = groups.settled
                if !settled.isEmpty {
                    settledHeader(count: settled.count)
                    if showSettledThreads {
                        ForEach(settled) { thread in
                            conversationRow(thread)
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
        return VStack(spacing: 6) {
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
                .controlSize(.regular)
                .padding(.bottom, 6)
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

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                dismissKeyboard()
                chat.openTodayStream()
            } label: {
                VStack(alignment: .leading, spacing: 14) {
                    if isComposerFocused && !usesSplitView {
                        Text("Today").font(.title3.bold())
                    } else {
                        HStack(spacing: 10) {
                            CompanionGreeting(language: language)
                            Spacer(minLength: 0)
                            if !typeSize.isAccessibilitySize { EmberOrbView(size: 72).padding(.trailing, 10) }
                        }
                    }
                    if isRunning {
                        InlineProgress(title: "Working…").foregroundStyle(AppTheme.running)
                    }
                    if let stream, request == nil { attentionLabel(stream) }
                    if let previewText {
                        Text(verbatim: previewText)
                            .font(.body)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if stream == nil {
                        Text("Start today's conversation below.").foregroundStyle(AppTheme.supportingText)
                    }
                }
                .foregroundStyle(AppTheme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Open Today")

            HStack {
                if let stream, let preview, previewText != nil {
                    listenButton(for: stream, preview: preview, prominent: true)
                }
                Spacer()
                Button {
                    dismissKeyboard()
                    chat.openTodayStream()
                } label: {
                    HStack {
                        Text(verbatim: language == .estonian ? "Tänane vestlus" : "Today’s chat")
                        Image(systemName: "chevron.forward").font(.caption.bold())
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.supportingText)
                    .formControlTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Today")
            }
            if let request {
                DaybookQuestion(chat: chat, request: request) { reviewing = request.key }
                    .padding(16)
                    .velaCard(cornerRadius: 22)
            }
        }
        .padding(.horizontal, 6)
        .tag(chat.todayDestination)
    }

    private func runningStatus(_ status: String?) -> LocalizedStringKey {
        switch status?.lowercased() {
        case "preparing": return "Preparing"
        case "queued": return "Queued"
        case "starting": return "Starting"
        default: return "Working"
        }
    }

    private func runningRow(_ thread: T3ThreadSummary) -> some View {
        HStack(spacing: 12) {
            Button {
                dismissKeyboard()
                chat.openThreadInChat(thread.id)
            } label: {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(AppTheme.running)
                        .accessibilityHidden(true)
                    threadHeading {
                        Text(ThreadDisplay.title(for: thread.title, language: language))
                            .font(.body.weight(.medium))
                            .foregroundStyle(AppTheme.ink)
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                        HStack(spacing: 6) {
                            Text(runningStatus(thread.status))
                            Image(systemName: "chevron.forward").font(.caption.bold())
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.running)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

        }
        .padding(.horizontal, 6)
        .accessibilityAction(named: "Stop") { stopping = thread }
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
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
            HStack(spacing: 6) {
                Image(systemName: isPlaying ? "stop.fill" : "speaker.wave.2")
                if prominent { Text(isPlaying ? LocalizedStringKey("Stop") : "Listen") }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(prominent ? AppTheme.accent : AppTheme.supportingText)
            .frame(minWidth: 44, minHeight: 44)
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
            VelaPill(
                failed ? LocalizedStringKey("Failed") : LocalizedStringKey("Needs input"),
                systemImage: failed ? "exclamationmark.triangle" : "questionmark.bubble",
                tint: failed ? AppTheme.destructive : AppTheme.attention,
                background: failed ? AppTheme.destructiveSoft : AppTheme.attentionSoft
            )
        }
    }

    @ViewBuilder private func searchRows(for term: String) -> some View {
        let snapshot = chat.searchSnapshot(for: term)
        VelaSectionHeader("Results", count: snapshot.phase == .complete ? snapshot.threads.count : nil) {
            if snapshot.phase == .searching {
                ProgressView()
                    .controlSize(.small)
                    .tint(AppTheme.accent)
                    .accessibilityLabel("Searching…")
            }
        }
        .accessibilityLabel(Text("Results"))
        .accessibilityValue(snapshot.phase == .complete ? Text(snapshot.threads.count, format: .number) : Text(""))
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

    private func settledHeader(count: Int) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                showSettledThreads.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Text("Settled").feedHeading()
                Spacer()
                Text(verbatim: String(format: "%02d", count))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(AppTheme.supportingText)
                    .accessibilityHidden(true)
                Image(systemName: showSettledThreads ? "chevron.down" : "chevron.forward")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.supportingText)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settled")
        .accessibilityValue(showSettledThreads ? Text("Expanded, \(count)") : Text("Collapsed, \(count)"))
        .accessibilityAddTraits(.isHeader)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 2, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func daybookHeading(
        _ title: LocalizedStringKey,
        tint: Color = AppTheme.supportingText,
        count: Int? = nil,
        listen: [T3ThreadSummary] = []
    ) -> some View {
        VelaSectionHeader(title, tint: tint, count: count) {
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
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(AppTheme.accentSoft, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
            }
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 2, trailing: 16))
        .listRowBackground(Color.clear)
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
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                dismissKeyboard()
                chat.openThreadInChat(thread.id)
            } label: {
                HStack {
                    Label(ThreadDisplay.title(for: thread.title, language: language),
                          systemImage: request == nil ? "exclamationmark.bubble.fill" : "questionmark.bubble.fill")
                    Spacer()
                    Image(systemName: "chevron.forward").font(.caption.bold())
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.accent)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let request {
                DaybookQuestion(chat: chat, request: request) { reviewing = request.key }
                if let preview, !preview.isEmpty {
                    listenButton(for: thread, preview: preview, prominent: true)
                }
            } else {
                attentionLabel(thread)
                if let preview, thread.status?.lowercased() != "failed" {
                    Text(FeedPreview.text(preview))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                    listenButton(for: thread, preview: preview, prominent: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 16)
        .velaCard(cornerRadius: 22)
        .feedRow()
        .modifier(ThreadSwipeActions(chat: chat, connection: connection, thread: thread))
    }

    private func recentHeader(_ threads: [T3ThreadSummary]) -> some View {
        let playable = threads.filter { $0.pinned || $0.needsAttention(at: chat.dailyNow()) }
        let playing = voice.playingMessageId == "briefing" && voice.speechEngine.isSpeaking
        return VStack(spacing: 6) {
            Divider()
            threadHeading {
                Text(verbatim: language == .estonian ? "Kinnitatud ja hiljutised" : "Pinned & recent")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if !typeSize.isAccessibilitySize { Spacer() }
                Button {
                    searchPresented = true
                    searchFocused = true
                } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: language == .estonian ? "Kõik vestlused" : "All threads")
                        Image(systemName: "chevron.forward").font(.caption.bold())
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .formControlTarget()
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6)
        .contextMenu {
            if playable.count > 1 {
                Button(playing ? LocalizedStringKey("Stop") : "Play All",
                       systemImage: playing ? "stop.fill" : "play.fill") {
                    if playing { voice.toggleSpeakMessage(id: "briefing", text: "") }
                    else { Task { await voice.playAttentionBriefings(playable) } }
                }
            }
        }
        .feedRow()
    }

    private func conversationRow(_ thread: T3ThreadSummary) -> some View {
        let unread = !thread.settled && !thread.needsAction && thread.needsAttention(at: chat.dailyNow())
        let symbol = thread.settled ? "checkmark.circle.fill" : thread.pinned ? "pin.fill" : unread ? "text.bubble.fill" : "clock"
        return HStack(spacing: 4) {
            Button {
                dismissKeyboard()
                chat.openThreadInChat(thread.id)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: symbol)
                        .font(.subheadline)
                        .foregroundStyle(thread.settled ? AppTheme.settledCheck :
                                         thread.pinned || unread ? AppTheme.accent : AppTheme.supportingText)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                    threadHeading {
                        HStack {
                            Text(ThreadDisplay.title(for: thread.title, language: language))
                                .font(.body.weight(unread ? .semibold : .medium))
                                .fixedSize(horizontal: false, vertical: true)
                            if unread {
                                Circle().fill(AppTheme.accent).frame(width: 7, height: 7)
                                    .accessibilityHidden(true)
                            }
                        }
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                        if let time = replyTime(thread) {
                            Text(time)
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(AppTheme.supportingText)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(thread.settled ? Text("Settled") : thread.pinned ? Text("Pinned") :
                                unread ? Text(verbatim: language == .estonian ? "Lugemata" : "Unread") : Text(""))
            if (thread.pinned || unread), !thread.settled, let preview = chat.threadReplyPreviews[thread.id],
               !FeedPreview.text(preview).isEmpty {
                listenButton(for: thread, preview: preview)
            }
        }
        .padding(.horizontal, 6)
        .listRowInsets(EdgeInsets(top: 1, leading: 16, bottom: 1, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .modifier(ThreadSwipeActions(chat: chat, connection: connection, thread: thread))
    }
}

struct DaybookQuestion: View {
    let chat: ChatStore
    let request: DaybookRequest
    let review: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let state = chat.runStates[request.key]
        let blocked = state?.busy == true && state?.loadingQuestionID != request.requestID
        VStack(alignment: .leading, spacing: 10) {
            if state?.unconfirmedQuestionID != request.requestID,
               let question = state?.question, question.requestId == request.requestID,
               let prompt = question.daybookPrompt {
                Text(verbatim: prompt.text)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(AppTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if typeSize.isAccessibilitySize || prompt.optionDescriptions.contains(where: { !$0.isEmpty }) {
                    buttons(for: question, prompt: prompt, horizontal: false)
                } else {
                    ViewThatFits(in: .horizontal) {
                        buttons(for: question, prompt: prompt, horizontal: true)
                        buttons(for: question, prompt: prompt, horizontal: false)
                    }
                }
                if prompt.allowsCustomAnswer {
                    Button("Your answer", systemImage: "pencil", action: review)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                        .buttonStyle(.plain)
                        .formControlTarget()
                }
            } else if state?.busy == true {
                InlineProgress(title: "Loading…").formControlTarget()
            } else {
                Button("Review in Activity", systemImage: "questionmark.bubble", action: review)
                    .font(.subheadline.weight(.semibold))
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
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            ForEach(prompt.options.indices, id: \.self) { index in
                let option = prompt.options[index]
                let detail = prompt.optionDescriptions[index]
                Button {
                    Task { await chat.answerFromDaybook(request, question: question, option: option) }
                } label: {
                    VStack(spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: option)
                            Image(systemName: "arrow.up").accessibilityHidden(true)
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                        if !detail.isEmpty {
                            Text(verbatim: detail)
                                .font(.caption)
                                .foregroundStyle(AppTheme.supportingText)
                        }
                    }
                    .fixedSize(horizontal: horizontal, vertical: true)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Sends this answer")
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
                .tint(AppTheme.attention)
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
                    .tint(AppTheme.attention)
                } else {
                    Button {
                        Task {
                            await chat.organizeThread(thread.id, action: .settle)
                        }
                    } label: {
                        Label("Settle", systemImage: "checkmark.circle")
                    }
                    .tint(AppTheme.running)
                }
            }
    }
}
