import AVFoundation
import Foundation
import os
import Speech
import UIKit
import XCTest
import VelaCore

final class EditionTests: XCTestCase {
    func testLocalPeriodBoundariesAndPalette() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Tallinn"))
        let cases: [(String, Edition.Period, Bool)] = [
            ("04:59", .night, true), ("05:00", .morning, false),
            ("11:59", .morning, false), ("12:00", .afternoon, false),
            ("16:59", .afternoon, false), ("17:00", .evening, true),
            ("21:59", .evening, true), ("22:00", .night, true)
        ]
        for (clock, period, dark) in cases {
            let date = try Date("2026-07-14T\(clock):00+03:00", strategy: .iso8601)
            let edition = Edition(at: date, timeZone: zone)
            XCTAssertEqual(edition.period, period, clock)
            XCTAssertEqual(edition.isDark, dark, clock)
        }
    }

    func testArtworkFollowsLocalMidnight() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Tallinn"))
        let transitions: [(String, Edition.Season, Edition.Season)] = [
            ("03-01T00:00:00+02:00", .winter, .spring),
            ("06-01T00:00:00+03:00", .spring, .summer),
            ("09-01T00:00:00+03:00", .summer, .autumn),
            ("12-01T00:00:00+02:00", .autumn, .winter)
        ]
        for (timestamp, before, after) in transitions {
            let midnight = try Date("2026-\(timestamp)", strategy: .iso8601)
            XCTAssertEqual(Edition(at: midnight.addingTimeInterval(-1), timeZone: zone).season, before)
            let edition = Edition(at: midnight, timeZone: zone)
            XCTAssertEqual(edition.day, midnight)
            XCTAssertEqual(edition.season, after)
        }
    }
}

final class DisplayFormattingTests: XCTestCase {
    func testChatDatesAndRelativeTimesFollowTheSelectedLanguage() throws {
        let day = try Date("2026-12-12T12:00:00Z", strategy: .iso8601)
        XCTAssertTrue(DateDisplay.shortTodayLabel(for: day, language: .estonian).contains("dets"))
        for language in [VoiceLanguage.englishUS, .englishGB] {
            XCTAssertTrue(DateDisplay.shortTodayLabel(for: day, language: language).contains("Dec"))
        }
        let now = Date().ISO8601Format()
        XCTAssertEqual(DateDisplay.relativeString(from: now, language: .estonian), "Äsja")
        XCTAssertEqual(DateDisplay.relativeString(from: now, language: .englishUS), "Just now")
        let earlier = Date().addingTimeInterval(-3600).ISO8601Format()
        XCTAssertTrue(try XCTUnwrap(DateDisplay.relativeString(from: earlier, language: .estonian)).contains("eest"))
        XCTAssertTrue(try XCTUnwrap(DateDisplay.relativeString(from: earlier, language: .englishGB)).contains("ago"))
        XCTAssertNil(DateDisplay.relativeString(from: nil, language: .estonian))
    }

    func testRoutineAgendaOrdersUpcomingAndSeparatesNonClockTriggers() throws {
        let now = try Date("2026-07-14T06:00:00Z", strategy: .iso8601)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func row(_ id: String, _ date: String?, _ kind: T3RoutineSchedule.Kind = .fixedTime,
                 enabled: Bool = true, blocked: Bool = false) -> T3ScheduledRoutine {
            T3ScheduledRoutine(id: id, title: id, prompt: nil, enabled: enabled, schedule: .init(type: kind),
                               nextRunAt: date, blockedByPolicy: blocked ? "Unavailable" : nil)
        }
        let first = "2026-07-14T09:30:00Z"
        let agenda = RoutineAgenda([
            row("tomorrow", "2026-07-15T10:00:00Z"),
            row("late", "2026-07-14T11:00:00Z"),
            row("paused", first, enabled: false),
            row("webhook", first, .webhook),
            row("blocked", first, blocked: true),
            row("missing", nil),
            row("first", first, .once)
        ], now: now, calendar: calendar)
        XCTAssertEqual(agenda.firstID, "first")
        XCTAssertEqual(agenda.days.keys.sorted().flatMap { agenda.days[$0]!.map(\.id) },
                       ["first", "late", "tomorrow"])
        XCTAssertEqual(agenda.other.map(\.id), ["webhook", "blocked", "missing"])
        XCTAssertEqual(agenda.paused.map(\.id), ["paused"])
        XCTAssertEqual(RoutineAgenda.cadence(.init(type: .fixedTime), language: .englishUS), "Every day")
        XCTAssertEqual(RoutineAgenda.cadence(.init(type: .once), language: .estonian), "Üks kord")
        XCTAssertEqual(RoutineAgenda.cadence(.init(type: .interval, everyMs: 1_800_000), language: .englishUS),
                       "Every 30 min")
    }

    func testReplyDisclosuresHideUnknownCompletionButPreserveActionableRuns() {
        let key = T3RunKey(serverID: UUID(), projectId: "p", threadId: "t", runId: "r")
        var state = RunState(key: key)
        state.update(status: "completed", questions: [], requests: nil, work: nil)
        XCTAssertEqual(state.progress.phase, .unknown)
        XCTAssertFalse(state.showsReplyActivity)
        state.update(status: "waiting", questions: ["q"], requests: 1, work: nil)
        XCTAssertTrue(state.showsReplyActivity)
        state.update(status: "failed", questions: [], requests: nil, work: nil)
        XCTAssertTrue(state.showsReplyActivity)
    }

    @MainActor func testPipeTableWithInlineMarkupAndSurroundingText() {
        let source = #"""
        Options
        | Train | Stops | Fare |
        | :--- | :---: | ---: |
        **A** | 0 | €24
        | B \| C | | `x|y` |
        End
        """#
        XCTAssertEqual(MarkdownBlockView.parseBlocks(source), [
            .paragraph(id: 0, text: "Options"),
            .table(id: 1, columns: [.leading, .center, .trailing], rows: [
                ["Train", "Stops", "Fare"], ["**A**", "0", "€24"], ["B | C", "", "`x|y`"]
            ]),
            .paragraph(id: 2, text: "End")
        ])
    }

    @MainActor func testMalformedTablesAndFencedPipesRemainIntact() {
        for text in ["A | B\n--- | x", "A | B\n--- | --- | ---", "a | b\n---"] {
            XCTAssertEqual(MarkdownBlockView.parseBlocks(text), [.paragraph(id: 0, text: text)])
        }
        let code = "A | B\n--- | ---\n1 | 2"
        XCTAssertEqual(MarkdownBlockView.parseBlocks("```\n\(code)\n```"),
                       [.codeBlock(id: 0, language: nil, code: code)])
    }

    func testFeedPreviewSeparatesMarkdownBlocksAndKeepsLinkText() {
        let markdown = "## Plans\nMeet at the [park](https://example.org).\n- Pack **lunch**.\n- Bring water."
        XCTAssertEqual(FeedPreview.text(markdown), "Plans Meet at the park. Pack lunch. Bring water.")
    }

    @MainActor func testFeedPreviewAndMarkdownBlocksStripTrailingTaskBlocksBeforeTruncationAndPreserveUnrelatedCode() {
        let validReport = """
        ## Inbox Summary
        Alex moved the [booking](https://example.org) deadline to **Wednesday at 17:00**.

        ```json
        {"booking": "Wednesday"}
        ```

        ```vela-tasks
        {"version": 1, "coverage": "complete", "issues": [], "tasks": [{"source": "gmail", "title": "Confirm"}]}
        ```
        """
        let preview = FeedPreview.text(validReport)
        XCTAssertTrue(preview.contains("Inbox Summary"))
        XCTAssertTrue(preview.contains("Wednesday at 17:00"))
        XCTAssertTrue(preview.contains("booking"))
        XCTAssertFalse(preview.contains("vela-tasks"))
        XCTAssertFalse(preview.contains("coverage"))

        // Malformed and unclosed trailing task blocks are hidden even when prose + block exceeds 480 chars.
        let longProse = String(repeating: "Booking update. ", count: 35)
        let truncatedUnclosed = longProse + "\n\n```vela-tasks\n{\"version\": 1, \"coverage\": \"complete\", \"tasks\": [{\"title\": \"Hidden"
        let truncatedPreview = FeedPreview.text(truncatedUnclosed)
        XCTAssertFalse(truncatedPreview.contains("vela-tasks"))
        XCTAssertFalse(truncatedPreview.contains("Hidden"))
        XCTAssertTrue(truncatedPreview.hasPrefix("Booking update."))

        // Short prose followed by an unclosed task block before the 480-char cutoff stays clean.
        let shortWithMalformed = "Only one email needs attention.\n\n```vela-tasks\n{ invalid json\n```"
        XCTAssertEqual(FeedPreview.text(shortWithMalformed), "Only one email needs attention.")
        XCTAssertEqual(FeedPreview.text("```vela-tasks\n{\"version\":1,\"coverage\":\"complete\",\"issues\":[],\"tasks\":[]}\n```"), "")

        // MarkdownBlockView preserves headings, bullets, and unrelated code blocks while hiding trailing task blocks.
        let blocks = MarkdownBlockView.parseBlocks(validReport)
        XCTAssertEqual(blocks, [
            .heading(id: 0, level: 2, text: "Inbox Summary"),
            .paragraph(id: 1, text: "Alex moved the [booking](https://example.org) deadline to **Wednesday at 17:00**."),
            .codeBlock(id: 2, language: "json", code: "{\"booking\": \"Wednesday\"}")
        ])

        let unclosedBlocks = MarkdownBlockView.parseBlocks("""
        - Confirm the hotel booking.

        ```vela-tasks
        {"version": 1, "tasks": [
        """)
        XCTAssertEqual(unclosedBlocks, [.bullet(id: 0, marker: "•", text: "Confirm the hotel booking.")])
    }

    func testOneTimeScheduleDisplaysTheLocalInstant() throws {
        let timestamp = "2026-04-04T23:45:00.000-06:00"
        let expected = try Date("2026-04-05T05:45:00Z", strategy: .iso8601)
        let schedule = T3RoutineSchedule(type: .once, runAt: timestamp)
        XCTAssertEqual(DateDisplay.scheduleSummary(schedule),
                       "Once · \(expected.formatted(date: .abbreviated, time: .shortened))")
        XCTAssertEqual(schedule.toDictionary()["runAt"] as? String, timestamp)
    }

    func testFixedTimeLabelsDistinguishScheduleAndDeviceZones() throws {
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let tallinn = try XCTUnwrap(TimeZone(identifier: "Europe/Tallinn"))
        let schedule = T3RoutineSchedule(type: .fixedTime, timeOfDay: "07:30", timeZone: london.identifier)
        let date = try Date("2026-12-21T07:30:00Z", strategy: .iso8601)
        XCTAssertTrue(DateDisplay.scheduleSummary(schedule, localZone: tallinn).contains(london.identifier))
        let local = DateDisplay.nextRun(date, for: schedule, language: .estonian, localZone: tallinn)
        XCTAssertTrue(local.contains("9:30") && local.contains(tallinn.identifier), local)
        XCTAssertFalse(DateDisplay.scheduleSummary(schedule, localZone: london).contains(london.identifier))
    }

    func testRecurrenceKeepsItsClockAcrossDaylightSavingAndLocalMidnight() throws {
        let tallinn = try XCTUnwrap(TimeZone(identifier: "Europe/Tallinn"))
        let london = T3RoutineSchedule(type: .fixedTime, timeOfDay: "03:30", timeZone: "Europe/London")
        let time = try XCTUnwrap(london.fixedTimeDate)
        let clock = T3RoutineSchedule.clockCalendar.dateComponents([.hour, .minute], from: time)
        XCTAssertEqual(clock.hour, 3)
        XCTAssertEqual(clock.minute, 30)
        // The Tallinn 03:00 hour is skipped on this day. 03:30 London is 05:30 in Tallinn.
        let spring = try Date("2026-03-29T02:30:00Z", strategy: .iso8601)
        let next = DateDisplay.nextRun(spring, for: london, language: .estonian, localZone: tallinn)
        XCTAssertTrue(next.contains("5:30") && next.contains(tallinn.identifier), next)
        let late = T3RoutineSchedule(type: .fixedTime, timeOfDay: "23:30", timeZone: "Europe/London")
        let endOfYear = try Date("2026-12-31T23:30:00Z", strategy: .iso8601)
        let local = DateDisplay.nextRun(endOfYear, for: late, language: .estonian, localZone: tallinn)
        XCTAssertTrue(local.contains("2027") && local.contains("1:30"), local)
    }

    func testWeekdayPickerPreservesTheServerDayNumbers() {
        XCTAssertEqual(DateDisplay.orderedWeekdays.first, Calendar.current.firstWeekday - 1)
        XCTAssertEqual(DateDisplay.orderedWeekdays.sorted(), Array(0...6))
        XCTAssertEqual(DateDisplay.weekdaySummary([0]), Calendar.current.shortStandaloneWeekdaySymbols[0])
        XCTAssertEqual(DateDisplay.weekdaySummary([0, 6]), "Weekends")
        XCTAssertEqual(DateDisplay.weekdaySummary([]), "Select at least one day")
    }
}

final class MicrophoneTapTests: XCTestCase {
    @MainActor func testDictationDetectsQuietIntegerMicrophoneAudioAfterResampling() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                                channels: 1, interleaved: false))
        let target = try XCTUnwrap(AudioDSP.makePCM16MonoFormat())
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: target))
        let capture = VADAudioCaptureBuffer(configuration: .iOSDefault)
        let detected = expectation(description: "Voice Mode can offer Send now")
        detected.assertForOverFulfill = false
        let tap = MicrophoneTap.dictation(
            converter: converter, targetFormat: target, buffer: capture, silenceTimeout: 1
        ) { level, step in
            if step.capturingSpeech && level > 0 { detected.fulfill() }
        }

        try await Task.detached {
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
            pcm.frameLength = pcm.frameCapacity
            let samples = try XCTUnwrap(pcm.int16ChannelData?[0])
            for index in 0..<18 {
                let start = index * Int(pcm.frameLength)
                let amplitude = index < 6 ? 50.0 : 500.0
                for frame in 0..<Int(pcm.frameLength) {
                    let phase = Double(start + frame) * 2 * .pi * 220 / format.sampleRate
                    samples[frame] = Int16(amplitude * sin(phase))
                }
                tap(pcm, AVAudioTime(sampleTime: Int64(start), atRate: format.sampleRate))
            }
        }.value
        await fulfillment(of: [detected], timeout: 3)
        let samples = try XCTUnwrap(capture.drainIfValid())
        XCTAssertGreaterThan(AudioDSP.computeRMS(pcm16: samples), 0.005)
    }

    @MainActor func testTapsAcceptAudioOffMainAndDeliverUpdatesOnMain() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let target = try XCTUnwrap(AudioDSP.makePCM16MonoFormat())
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: target))
        let capture = VADAudioCaptureBuffer(configuration: VADConfiguration(requiredSpeechFrames: 1))
        let input = AppleSpeechInput(SFSpeechAudioBufferRecognitionRequest())
        let dictation = expectation(description: "Dictation detected speech")
        let speech = expectation(description: "Speech meter updated")
        let playback = expectation(description: "Interruption retained its audio")

        let record = MicrophoneTap.dictation(
            converter: converter, targetFormat: target, buffer: capture, silenceTimeout: 1
        ) { level, step in
            MainActor.assertIsolated()
            XCTAssertEqual(level, 0.5, accuracy: 0.001)
            XCTAssertTrue(step.capturingSpeech)
            dictation.fulfill()
        }
        let recognize = MicrophoneTap.appleSpeech(input: input) { level in
            MainActor.assertIsolated()
            XCTAssertEqual(level, 0.5, accuracy: 0.001)
            speech.fulfill()
        }
        let monitor = MicrophoneTap.interruption(ready: 0) { copy, rms in
            MainActor.assertIsolated()
            XCTAssertEqual(rms, 0.1, accuracy: 0.001)
            XCTAssertEqual(copy.floatChannelData?[0][0], 0.1)
            playback.fulfill()
        }

        try await Task.detached {
            dispatchPrecondition(condition: .notOnQueue(.main))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
            pcm.frameLength = pcm.frameCapacity
            let samples = try XCTUnwrap(pcm.floatChannelData?[0])
            samples.update(repeating: 0.1, count: Int(pcm.frameLength))
            let time = AVAudioTime(sampleTime: 0, atRate: format.sampleRate)
            record(pcm, time)
            recognize(pcm, time)
            monitor(pcm, time)
            samples[0] = 0
        }.value
        input.endAudio()
        XCTAssertTrue(capture.hasBufferedAudio)
        await fulfillment(of: [dictation, speech, playback], timeout: 3)
    }
}

/// Logic tests run without the app host, a real server, or the user's Keychain.
final class VoiceSessionControllerTests: XCTestCase {
    @MainActor private func fixture(host: String = "first.invalid") throws -> (VoiceSessionController, T3InstanceConfig) {
        let suite = "vela.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineMCP.self]
        let session = URLSession(configuration: config)
        let controller = VoiceSessionController(secretStore: InMemorySecretStore(), session: session, defaults: defaults)
        addTeardownBlock {
            await MainActor.run {
                controller.stopWatcherLoop()
                controller.watch.resetAll()
                controller.chat.resetAll()
            }
            session.invalidateAndCancel()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        XCTAssertTrue(controller.connection.instances.isEmpty)
        let server = T3InstanceConfig(name: "First", baseURLString: "https://\(host)", authMode: .bearerToken)
        try controller.connection.oauthClient.saveBearerToken("fixture", for: server.id)
        controller.connection.instances = [server]
        controller.connection.activeInstanceId = server.id
        return (controller, server)
    }

    // A successful Watch launch schedules a refresh after returning. Let it
    // finish before teardown invalidates this test's offline URL session.
    @MainActor private func expectWatchRefresh(_ controller: VoiceSessionController) throws -> XCTestExpectation {
        let refresh = try XCTUnwrap(controller.watch.onRefreshWorkspace)
        let finished = expectation(description: "Watch workspace refresh completed")
        controller.watch.onRefreshWorkspace = { silent in
            await refresh(silent)
            finished.fulfill()
        }
        return finished
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor func testTodayKeepsPendingMessageAccessibleWhenThreadAppears() throws {
        let (controller, server) = try fixture()
        let draftRoute = ChatRoute(serverID: server.id, destination: .today)
        controller.chat.assistantThreads = [T3ThreadSummary(id: "daily", title: DailyStreamNaming.todayTitle())]
        controller.chat.pending[draftRoute] = PendingSend(text: "Hello", model: nil, destination: .today)
        controller.chat.openTodayStream()
        XCTAssertEqual(controller.chat.chatRoute, draftRoute)
        XCTAssertEqual(controller.chat.todayDestination, .today)
        controller.chat.pending[draftRoute] = nil
        controller.chat.openTodayStream()
        XCTAssertEqual(controller.chat.chatRoute?.destination, .thread("daily"))
    }

    @MainActor func testFeedAndTodayShareTextAndModelWhenThreadResolves() throws {
        let (controller, server) = try fixture()
        let chat = controller.chat
        let draft = try XCTUnwrap(chat.todayRoute)
        let model = T3ModelSelection(provider: "local", instanceId: "p", model: "test")
        chat.drafts[draft] = "Move the meeting to noon."
        chat.composerModelSelection = model
        chat.openTodayStream()
        chat.assistantThreads = [.init(id: "today", title: DailyStreamNaming.todayTitle())]
        let thread = ChatRoute(serverID: server.id, destination: .thread("today"))
        XCTAssertEqual(chat.chatRoute, thread)
        XCTAssertEqual(chat.todayRoute, thread)
        XCTAssertNil(chat.drafts[draft])
        XCTAssertEqual(chat.drafts[thread], "Move the meeting to noon.")
        XCTAssertEqual(chat.composerModelSelection, model)

        chat.startNewChat()
        XCTAssertNil(chat.composerModelSelection)
        chat.chatRoute = nil
        XCTAssertEqual(chat.composerModelSelection, model)
        chat.openTodayStream()
        XCTAssertEqual(chat.drafts[thread], "Move the meeting to noon.")
        chat.clearState(for: server.id)
        XCTAssertNil(chat.composerModelSelection)
        XCTAssertTrue(chat.drafts.isEmpty)
    }

    @MainActor func testUnresolvedDraftDoesNotCrossMidnight() throws {
        let (controller, _) = try fixture()
        let chat = controller.chat
        let start = Date()
        chat.dailyNow = { start }
        let yesterday = try XCTUnwrap(chat.todayRoute)
        chat.drafts[yesterday] = "Yesterday only"
        chat.dailyNow = { start.addingTimeInterval(86400) }
        let today = try XCTUnwrap(chat.todayRoute)
        XCTAssertNotEqual(today, yesterday)
        XCTAssertNil(chat.drafts[today])
        XCTAssertEqual(chat.earlierDailyDrafts, [yesterday])
        chat.assistantThreads = [.init(id: "old", title: try XCTUnwrap(yesterday.dailyTitle))]
        XCTAssertTrue(chat.earlierDailyDrafts.isEmpty)
        chat.openThreadInChat("old")
        XCTAssertEqual(chat.drafts[try XCTUnwrap(chat.chatRoute)], "Yesterday only")
    }

    @MainActor func testFailureInTodayDoesNotBlockAnotherThreadOrLoseOriginal() async throws {
        let (controller, _) = try fixture()
        let chat = controller.chat
        chat.assistantThreads = [.init(id: "daily", title: DailyStreamNaming.todayTitle())]
        let route = try XCTUnwrap(chat.todayRoute)
        chat.submit("First", to: route)
        try await waitUntil { chat.pending[route]?.error != nil }
        chat.startNewChat()
        let other = try XCTUnwrap(chat.chatRoute)
        chat.drafts[other] = "Different"
        chat.openTodayStream()
        XCTAssertEqual(chat.chatRoute, route)
        chat.resolveUnsent(route, edit: true)
        XCTAssertEqual(chat.drafts[route], "First")
        XCTAssertEqual(chat.drafts[other], "Different")
        XCTAssertNil(chat.pending[route])
        await chat.loadChat(route)
        chat.submit("Second", to: route)
        try await waitUntil { chat.pending[route]?.error != nil }
        chat.resolveUnsent(route, edit: false)
        XCTAssertNil(chat.drafts[route])
        XCTAssertNil(chat.pending[route])
    }

    @MainActor func testThreadSearchShowsLocalMatchesBeforeMergingWorkspaceResults() async throws {
        let (controller, _) = try fixture()
        let chat = controller.chat
        chat.assistantThreads = [.init(id: "one", title: "Desk"), .init(id: "two", title: "Today")]
        chat.threadReplyPreviews["two"] = "Delivery"
        let initial = chat.searchSnapshot(for: "de")
        XCTAssertEqual(initial.phase, .waiting)
        XCTAssertEqual(initial.threads.map(\.id), ["one", "two"])

        await chat.searchThreads(" de ")
        let finished = chat.searchSnapshot(for: "de")
        XCTAssertEqual(finished.phase, .complete)
        XCTAssertEqual(finished.threads.map(\.id), ["one", "two", "three"])

        let changed = chat.searchSnapshot(for: "unmatched")
        XCTAssertEqual(changed.phase, .waiting)
        XCTAssertTrue(changed.threads.isEmpty)
        await chat.searchThreads("unmatched")
        XCTAssertEqual(chat.searchSnapshot(for: "unmatched").phase, .complete)
        XCTAssertTrue(chat.searchSnapshot(for: "unmatched").threads.isEmpty)
    }

    @MainActor func testThreadSearchFailureKeepsLocalResultsAndCanRetry() async throws {
        let (controller, _) = try fixture()
        let chat = controller.chat
        chat.assistantThreads = [.init(id: "local", title: "Retry")]
        OfflineMCP.clearRecordedCalls(for: "first.invalid")
        await chat.searchThreads("retry")
        let failed = chat.searchSnapshot(for: "retry")
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertEqual(failed.threads.map(\.id), ["local"])
        await chat.searchThreads("retry")
        XCTAssertEqual(chat.searchSnapshot(for: "retry").phase, .complete)
    }

    @MainActor func testClearingDuringDebounceCancelsSearchWithoutShowingEmptyState() async throws {
        let (controller, _) = try fixture()
        let chat = controller.chat
        chat.searchResults = [.init(id: "old", title: "Old")]
        let pending = Task { await chat.searchThreads("de") }
        try await waitUntil { chat.searchResults.isEmpty }
        XCTAssertEqual(chat.searchSnapshot(for: "de").phase, .waiting)
        await chat.searchThreads("")
        await pending.value
        XCTAssertTrue(chat.searchResults.isEmpty)
        XCTAssertEqual(chat.searchSnapshot(for: "de").phase, .waiting)
    }

    @MainActor func testSearchOnlyThreadKeepsItsActionsAfterSearchDismissal() async throws {
        let (controller, _) = try fixture()
        let chat = controller.chat
        chat.searchResults = [.init(id: "old", title: "Old trip", settled: true, pinned: true)]
        chat.openThreadInChat("old")
        XCTAssertEqual(chat.summary(for: "old")?.settled, true)
        await chat.organizeThread("old", action: .unpin)
        XCTAssertEqual(chat.searchResults.first?.pinned, false)
        chat.searchResults = []
        XCTAssertEqual(chat.summary(for: "old")?.pinned, false)
        XCTAssertEqual(chat.summary(for: "old")?.settled, true)
        await chat.organizeThread("old", action: .unsettle)
        XCTAssertEqual(chat.summary(for: "old")?.settled, false)
        chat.resetForActivation()
        XCTAssertNil(chat.summary(for: "old"))
    }

    @MainActor func testRejectedOrganizationKeepsBothListsAndSelection() async throws {
        let (controller, _) = try fixture()
        let chat = controller.chat
        let item = T3ThreadSummary(id: "reject", title: "Private", settled: true, pinned: true)
        chat.assistantThreads = [item]
        chat.searchResults = [item]
        chat.openThreadInChat("reject")
        await chat.organizeThread("reject", action: .archive)
        XCTAssertEqual(chat.assistantThreads, [item])
        XCTAssertEqual(chat.searchResults, [item])
        XCTAssertEqual(chat.activeChatThreadId, "reject")
        XCTAssertNotNil(chat.workspaceError)
    }

    @MainActor func testBriefingAndBadgePrioritizeWaitingAndFailedStates() throws {
        let (controller, _) = try fixture()
        controller.connection.settings.language = .englishUS
        let failed = T3ThreadSummary(id: "today", title: DailyStreamNaming.todayTitle(), status: "failed")
        let waiting = T3ThreadSummary(id: "wait", title: "Dinner", status: "waiting")
        let completed = T3ThreadSummary(id: "done", title: "Trip", status: "completed")
        controller.chat.assistantThreads = [failed, waiting, completed]
        XCTAssertEqual(controller.chat.attentionThreads, [waiting, completed])
        XCTAssertEqual(controller.chat.actionableCount, 2)
        XCTAssertEqual(controller.voice.briefingText(for: failed, preview: "Old answer"), "Task failed.")
        XCTAssertEqual(controller.voice.briefingText(for: waiting, preview: "When?"), "Needs input. When?")
    }

    @MainActor func testLateReadCannotReplaceCurrentDetail() async throws {
        let (controller, server) = try fixture()
        let slow = ChatRoute(serverID: server.id, destination: .thread("slow"))
        let next = ChatRoute(serverID: server.id, destination: .thread("next"))
        controller.chat.openThreadInChat("slow")
        let first = Task { await controller.chat.loadChat(slow) }
        try await waitUntil { controller.chat.isLoadingChat }
        controller.chat.openThreadInChat("next")
        await controller.chat.loadChat(next)
        XCTAssertEqual(controller.chat.activeChatDetail?.threadId, "next")
        await first.value
        XCTAssertEqual(controller.chat.activeChatDetail?.threadId, "next")
        XCTAssertNil(controller.chat.chatError)
    }

    @MainActor func testFailedReadClearsPreviousChatAndDisablesStaleActions() async throws {
        let (controller, server) = try fixture()
        let old = ChatRoute(serverID: server.id, destination: .thread("garden"))
        let next = ChatRoute(serverID: server.id, destination: .thread("unavailable"))
        controller.chat.openThreadInChat("garden")
        await controller.chat.loadChat(old)
        XCTAssertEqual(controller.chat.activeChatDetail?.threadId, "garden")
        controller.chat.openThreadInChat("unavailable")
        XCTAssertNil(controller.chat.activeChatDetail)
        await controller.chat.loadChat(next)
        XCTAssertNotNil(controller.chat.chatError)
        controller.chat.submit("Wrong destination", to: old)
        controller.chat.submit("Still unavailable", to: next)
        XCTAssertTrue(controller.chat.pending.isEmpty)
        XCTAssertNil(controller.chat.activeChatDetail)
        XCTAssertEqual(controller.chat.chatRoute, next)
    }

    @MainActor func testAttachmentOnlyDraftFollowsTodayAndSurvivesFailedUpload() async throws {
        let (controller, server) = try fixture()
        let chat = controller.chat
        let draft = try XCTUnwrap(chat.todayRoute)
        let file = try T3Attachment(name: "report.pdf", mimeType: "application/pdf", data: Data([1]))
        let failed = try T3Attachment(name: "failed.txt", mimeType: "text/plain", data: Data([2]))
        chat.draftAttachments[draft] = [file, failed]
        chat.assistantThreads = [.init(id: "today", title: DailyStreamNaming.todayTitle())]
        let thread = ChatRoute(serverID: server.id, destination: .thread("today"))
        XCTAssertNil(chat.draftAttachments[draft])
        XCTAssertEqual(chat.draftAttachments[thread]?.map(\.id), [file.id, failed.id])
        let host = try XCTUnwrap(server.mcpURL?.host)
        OfflineMCP.clearRecordedCalls(for: host)
        chat.submit("", to: thread)
        try await waitUntil { chat.pending[thread]?.error != nil }
        XCTAssertEqual(chat.pending[thread]?.uncertain, false)
        XCTAssertNil(chat.draftAttachments[thread])
        let calls = OfflineMCP.recordedCalls(for: host)
        XCTAssertEqual(calls.filter { $0 == "t3_attachment_discard" }.count, 2)
        XCTAssertFalse(calls.contains("t3_thread_send_attachments"))
        XCTAssertFalse(calls.contains("t3_thread_send"))
        chat.resolveUnsent(thread, edit: true)
        XCTAssertEqual(chat.draftAttachments[thread]?.map(\.id), [file.id, failed.id])
        chat.clearState(for: server.id)
        XCTAssertTrue(chat.draftAttachments.isEmpty)
    }

    @MainActor func testAttachmentTimeoutRetriesWithoutUploadingAgain() async throws {
        let (controller, server) = try fixture()
        let host = try XCTUnwrap(server.mcpURL?.host)
        OfflineMCP.clearRecordedCalls(for: host)
        let chat = controller.chat
        let route = ChatRoute(serverID: server.id, destination: .thread("timeout"))
        chat.openThreadInChat("timeout")
        await chat.loadChat(route)
        chat.draftAttachments[route] = [try T3Attachment(name: "photo.jpg", mimeType: "image/jpeg", data: Data([1]))]
        chat.submit("Describe", to: route)
        try await waitUntil { chat.pending[route]?.error != nil }
        let request = try XCTUnwrap(chat.pending[route])
        XCTAssertTrue(request.uncertain)
        chat.retry(route)
        try await waitUntil { chat.pending[route]?.error != nil }
        XCTAssertEqual(chat.pending[route]?.id, request.id)
        let calls = OfflineMCP.recordedCalls(for: host)
        XCTAssertEqual(calls.filter { $0 == "t3_attachment_prepare_upload" }.count, 1)
        XCTAssertEqual(calls.filter { $0 == "t3_thread_send_attachments" }.count, 2)
        XCTAssertFalse(calls.contains("t3_attachment_discard"))
    }

    @MainActor func testSelectedFilesAndPhotosAreSnapshotted() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("original".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try await PromptImport.file(url)
        try Data("changed".utf8).write(to: url)
        XCTAssertEqual(try Data(contentsOf: file.fileURL), Data("original".utf8))
        XCTAssertEqual(file.mimeType, "text/plain")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }
        let png = try XCTUnwrap(image.pngData())
        let photo = try await PromptImport.photo(png)
        XCTAssertTrue(photo.isImage)
        XCTAssertEqual(photo.mimeType, "image/png")
        XCTAssertEqual(try Data(contentsOf: photo.fileURL), png)
        let preview = await PromptImport.preview(photo.fileURL)
        XCTAssertNotNil(preview)
    }

    @MainActor func testRejectedSendSurvivesRefreshAndRetriesSameAction() async throws {
        let (controller, server) = try fixture()
        let route = ChatRoute(serverID: server.id, destination: .thread("garden"))
        controller.chat.openThreadInChat("garden")
        await controller.chat.loadChat(route)
        controller.chat.submit("Remember pears", to: route)
        try await waitUntil { controller.chat.pending[route]?.error != nil }
        let failed = try XCTUnwrap(controller.chat.pending[route])
        XCTAssertTrue(failed.error?.contains("Send rejected") == true)
        XCTAssertFalse(failed.uncertain)
        await controller.refreshWorkspace()
        XCTAssertEqual(controller.chat.pending[route]?.text, "Remember pears")
        XCTAssertEqual(controller.chat.activeChatDetail?.status, "completed")
        XCTAssertTrue(controller.chat.watchedThreads.isEmpty)
        controller.chat.retry(route)
        try await waitUntil { controller.chat.pending[route]?.error != nil }
        XCTAssertEqual(controller.chat.pending[route]?.id, failed.id)
    }

    @MainActor func testHomeSendSkipsIdenticalTitleFromAnotherProjectAndKeepsFailedDraft() async throws {
        let (controller, server) = try fixture()
        let today = ChatRoute(serverID: server.id, destination: .today)
        controller.chat.submit("First message", to: today)
        try await waitUntil { controller.chat.pending[today]?.error != nil }
        XCTAssertEqual(controller.chat.chatRoute, today)
        XCTAssertEqual(controller.chat.pending[today]?.text, "First message")
        XCTAssertTrue(controller.chat.pending[today]?.error?.contains("Launch rejected") == true)
        XCTAssertEqual(controller.chat.pending[today]?.destination, .today)
        XCTAssertTrue(controller.chat.watchedThreads.isEmpty)
    }

    @MainActor func testExplicitModelFailureBlocksSend() async throws {
        let (controller, server) = try fixture()
        let route = ChatRoute(serverID: server.id, destination: .thread("garden"))
        controller.chat.openThreadInChat("garden")
        await controller.chat.loadChat(route)
        controller.chat.composerModelSelection = T3ModelSelection(provider: "local", instanceId: "p", model: "test")
        controller.chat.submit("Use this model", to: route)
        try await waitUntil { controller.chat.pending[route]?.error != nil }
        XCTAssertTrue(controller.chat.pending[route]?.error?.contains("Configuration rejected") == true)
        XCTAssertEqual(controller.chat.activeChatDetail?.model, "original")
        XCTAssertTrue(controller.chat.watchedThreads.isEmpty)
    }

    @MainActor func testServerSwitchDiscardsLateDetailAndScopesPreviews() async throws {
        let (controller, server) = try fixture()
        let route = ChatRoute(serverID: server.id, destination: .thread("slow"))
        controller.chat.openThreadInChat("slow")
        controller.chat.threadReplyPreviews["slow"] = "First server"
        controller.connection.assistantProjectId = "old-project"
        let loading = Task { await controller.chat.loadChat(route) }
        try await waitUntil { controller.chat.isLoadingChat }
        let other = T3InstanceConfig(name: "Second", baseURLString: "https://second.invalid", authMode: .bearerToken)
        controller.connection.instances.append(other)
        controller.connection.selectInstance(other)
        await loading.value
        XCTAssertNil(controller.chat.chatRoute)
        XCTAssertNil(controller.chat.activeChatDetail)
        XCTAssertNil(controller.connection.assistantProjectId)
        XCTAssertTrue(controller.chat.threadReplyPreviews.isEmpty)
    }

    @MainActor func testCredentialReplacementClearsUnsentDraftsAndRetries() async throws {
        let (controller, server) = try fixture()
        let route = ChatRoute(serverID: server.id, destination: .new)
        controller.chat.drafts[route] = "Private prompt"
        controller.chat.pending[route] = PendingSend(text: "Unsent", model: nil, destination: .new)
        let saved = try controller.connection.saveServer(server, replacing: server.id, token: "replacement")
        XCTAssertEqual(saved.id, server.id)
        XCTAssertTrue(controller.chat.drafts.isEmpty)
        XCTAssertTrue(controller.chat.pending.isEmpty)
        // Let the new account's automatic refresh finish before tearing down its URLSession.
        try await waitUntil { controller.connection.assistantProjectId == "p" && !controller.chat.isRefreshingWorkspace }
    }

    @MainActor func testQueuedLaunchCannotUseReplacementCredentials() async throws {
        let (controller, server) = try fixture()
        let route = ChatRoute(serverID: server.id, destination: .new)
        controller.chat.submit("Previous account prompt", to: route)
        XCTAssertNotNil(controller.chat.pending[route])
        _ = try controller.connection.saveServer(server, replacing: server.id, token: "replacement")
        controller.chat.submit("New account prompt", to: route)
        try await waitUntil { controller.chat.pending[route]?.error != nil }
        XCTAssertEqual(controller.chat.pending[route]?.text, "New account prompt")
        try await waitUntil { controller.connection.assistantProjectId == "p" && !controller.chat.isRefreshingWorkspace }
    }

    @MainActor func testConnectionTestDoesNotCommitOrReuseTokenOnOriginChange() async throws {
        let (controller, server) = try fixture()
        var edited = server
        edited.baseURLString = "https://second.invalid"
        do {
            _ = try await controller.connection.testConnection(for: edited)
            XCTFail("Missing fresh credentials")
        } catch T3OAuthError.notAuthorized {}
        _ = try await controller.connection.testConnection(for: edited, bearerToken: "replacement")
        XCTAssertEqual(controller.connection.activeInstance, server)
        let token = try await controller.connection.oauthClient.validAccessToken(for: server)
        XCTAssertEqual(token, "fixture")
    }
}

private final class OfflineMCP: URLProtocol {
    private static let recordedCallsByHost = OSAllocatedUnfairLock<[String: [String]]>(initialState: [:])

    static func recordedCalls(for host: String) -> [String] {
        recordedCallsByHost.withLock { $0[host, default: []] }
    }

    static func clearRecordedCalls(for host: String) {
        recordedCallsByHost.withLock { $0[host] = nil }
    }

    private func daybookResponse(host: String, tool: String, args: [String: Any]) -> [String: Any] {
        let calls = Self.recordedCalls(for: host)
        let waiting = !calls.contains("respond") || host.hasPrefix("daybook-unconfirmed-") || host.hasPrefix("daybook-lag-")
        var thread: [String: Any] = [
            "threadId": "ferry", "title": "Island trip", "projectId": "p", "status": "running",
            "latestRunId": "r1", "activeRunId": "r1", "waitingForInput": waiting,
            "pendingRequestCount": waiting ? 1 : 0, "pendingQuestionRequestIds": waiting ? ["q"] : []
        ]
        switch tool {
        case "t3_thread_list":
            return ["threads": [thread]]
        case "t3_thread_read":
            if host.hasPrefix("daybook-replaced-"), calls.contains("t3_pending_request") {
                thread["pendingQuestionRequestIds"] = ["replacement"]
            }
            return ["thread": thread, "recentRuns": [["runId": "r1", "status": "running"]], "items": []]
        case "t3_pending_request":
            XCTAssertEqual(args["threadId"] as? String, "ferry")
            XCTAssertEqual(args["requestId"] as? String, "q")
            if args["action"] as? String == "respond" {
                XCTAssertEqual(args["answers"] as? [String: String], ["time": "11:40 AM"])
                Self.recordedCallsByHost.withLock { $0[host, default: []].append("respond") }
                return host.hasPrefix("daybook-unconfirmed-") ? [:] : ["sequence": 1]
            }
            XCTAssertEqual(args["action"] as? String, "read")
            let changed = host.hasPrefix("daybook-changed-") && calls.filter { $0 == tool }.count > 1
            let prompt: [String: Any] = [
                "id": "time", "question": "Which ferry should I plan around?",
                "options": [["label": "9:10 AM"], ["label": changed ? "12:30 PM" : "11:40 AM"]]
            ]
            if host.hasPrefix("daybook-form-") {
                return ["requestId": "q", "questions": [prompt, ["id": "notes", "question": "Any notes?"]]]
            }
            return ["requestId": "q", "questions": [prompt]]
        default: return [:]
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            if let url = request.url, url.path.hasPrefix("/api/attachments/upload/") {
                let response = HTTPURLResponse(url: url, statusCode: url.lastPathComponent == "failed.txt" ? 413 : 200,
                                               httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let raw: Any
            if let body = request.httpBody {
                raw = try JSONSerialization.jsonObject(with: body)
            } else if let input = request.httpBodyStream {
                input.open()
                defer { input.close() }
                raw = try JSONSerialization.jsonObject(with: input)
            } else { throw URLError(.cannotParseResponse) }
            guard let body = raw as? [String: Any], let url = request.url else { throw URLError(.badURL) }
            let params = body["params"] as? [String: Any]
            let args = params?["arguments"] as? [String: Any]
            let thread = args?["threadId"] as? String ?? ""
            let tool = params?["name"] as? String
            if let tool, let host = url.host {
                Self.recordedCallsByHost.withLock { $0[host, default: []].append(tool) }
            }
            if url.host?.hasPrefix("unreachable-") == true {
                let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("unavailable".utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            var payload: [String: Any] = [:]
            var failure: String?
            switch tool {
            case let name? where url.host?.hasPrefix("daybook-") == true &&
                ["t3_thread_list", "t3_thread_read", "t3_pending_request"].contains(name):
                payload = daybookResponse(host: url.host ?? "", tool: name, args: args ?? [:])
            case "t3_thread_read":
                if thread == "unavailable" { failure = "Unavailable" }
                payload = ["threadId": thread, "title": thread, "model": "original", "status": "completed", "items": []]
                if thread == "welcome" {
                    payload["projectId"] = "p"
                    payload["latestRunId"] = "r1"
                    payload["items"] = [["role": "assistant", "text": "Test reply"]]
                }
                if thread == "activity", args?["view"] as? String == "activity" {
                    payload = [
                        "thread": ["threadId": thread, "projectId": "p"],
                        "recentRuns": [["runId": "r1", "status": "completed"]],
                        "items": [[
                            "sourceThreadId": thread, "runId": "r1", "position": 1, "itemId": "tool",
                            "type": "dynamic_tool", "status": "completed",
                            "text": #"{"toolName":"sample-library.read_book","input":{"identifier":"example.md"}}"#
                        ]]
                    ]
                }
                if thread == "approval" {
                    let metadata: [String: Any] = [
                        "threadId": thread, "projectId": "p", "activeRunId": "r1", "latestRunId": "r1",
                        "runtimeMode": "approval-required", "pendingRequestCount": 1, "itemCount": 13,
                        "status": "running", "link": "https://app.t3.codes/threads/\(UUID().uuidString)/approval"
                    ]
                    payload = ["thread": metadata, "items": []]
                    if args?["view"] as? String == "activity" {
                        payload["items"] = [[
                            "sourceThreadId": thread, "runId": "r1", "position": 12, "itemId": "request",
                            "type": "approval_request", "status": "waiting", "text": "Allow this tool?"
                        ]]
                    }
                }
            case "t3_thread_search":
                let query = args?["query"] as? String
                if query == "retry", let host = url.host,
                   Self.recordedCalls(for: host).filter({ $0 == tool }).count == 1 {
                    failure = "Search unavailable"
                } else if query == "de" {
                    payload["threads"] = [
                        ["threadId": "one", "title": "Desk", "projectId": "p"],
                        ["threadId": "three", "title": "Details", "projectId": "p"],
                        ["threadId": "other", "title": "Desk", "projectId": "other"]
                    ]
                } else {
                    payload["threads"] = []
                }
            case "t3_thread_list":
                if url.host?.hasPrefix("poll-") == true {
                    payload["threads"] = [[
                        "threadId": "welcome",
                        "title": "Welcome",
                        "status": "completed",
                        "projectId": "p",
                        "updatedAt": "2026-12-20T10:00:00Z",
                        "latestRunId": "r1"
                    ]]
                } else {
                    payload["threads"] = [["threadId": "foreign", "title": DailyStreamNaming.todayTitle(), "projectId": "other"]]
                }
            case "t3_thread_launch":
                XCTAssertNotEqual(args?["message"] as? String, "Previous account prompt")
                if args?["message"] as? String == "My edited greeting" {
                    XCTAssertEqual(args?["projectId"] as? String, "p")
                    XCTAssertEqual(args?["runtimeMode"] as? String, "approval-required")
                    payload = ["threadId": "welcome", "runId": "first"]
                } else if (args?["message"] as? String)?.hasPrefix("Plan dinner for Friday") == true {
                    payload = ["threadId": "dinner-thread", "runId": "r-dinner"]
                } else {
                    failure = "Launch rejected"
                }
            case "list_scheduled_tasks":
                if url.host?.hasPrefix("poll-") == true {
                    payload["tasks"] = []
                } else {
                    payload["tasks"] = [["id": "missing", "title": "Notes"]]
                }
            case "t3_thread_organize":
                if thread == "reject" { failure = "Organize rejected" }
                else { payload["threadId"] = thread }
            case "t3_attachment_prepare_upload":
                let upload = try XCTUnwrap(args?["upload"] as? [String: Any])
                let name = try XCTUnwrap(upload["name"] as? String)
                payload = ["attachmentId": UUID().uuidString, "relativeUrl": "/api/attachments/upload/\(name)"]
            case "t3_thread_send_attachments":
                let files = try XCTUnwrap(args?["attachments"] as? [[String: Any]])
                XCTAssertEqual(files.first?["type"] as? String, "image")
                if thread == "timeout" { throw URLError(.timedOut) }
                payload = ["threadId": thread, "runId": "image"]
            case "t3_thread_send": failure = "Send rejected"
            case "t3_thread_configure": failure = "Configuration rejected"
            case "t3_project_list": payload["projects"] = [["id": "p", "title": "Assistant"]]
            case "orchestrator_capabilities":
                payload["providers"] = [["providerInstanceId": "p", "driverKind": "local",
                                         "models": [["id": "test"]]] as [String: Any]]
            default: break
            }
            var result: [String: Any] = ["structuredContent": payload]
            if let failure { result = ["isError": true, "content": [["type": "text", "text": failure]]] }
            let data = try JSONSerialization.data(withJSONObject: ["id": body["id"] ?? 0, "jsonrpc": "2.0", "result": result])
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            nonisolated(unsafe) let proto = self
            let finish: @Sendable () -> Void = {
                proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                proto.client?.urlProtocol(proto, didLoad: data)
                proto.client?.urlProtocolDidFinishLoading(proto)
            }
            if thread == "slow" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { finish() }
            } else { finish() }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

extension VoiceSessionControllerTests {
    func testDaybookPlacesEachConversationOnceAndKeepsQuestionsAheadOfPins() {
        let rows: [T3ThreadSummary] = [
            .init(id: "today", title: "Today", status: "running", waitingForInput: true),
            .init(id: "reply", title: "Reply", status: "completed"),
            .init(id: "pin", title: "Pinned", status: "completed", pinned: true),
            .init(id: "question", title: "Ferry", status: "running", pinned: true, pendingRequestCount: 1),
            .init(id: "running", title: "Bikes", status: "running", pinned: true),
            .init(id: "failure", title: "Trip", status: "failed", snoozed: true),
            .init(id: "later", title: "Later", status: "completed", snoozed: true),
            .init(id: "done", title: "Done", status: "failed", settled: true, pinned: true)
        ]
        let groups = DaybookSections(threads: rows, todayID: "today", now: Date())
        XCTAssertEqual(groups.attention.map(\.id), ["question", "failure"])
        XCTAssertEqual(groups.running.map(\.id), ["running"])
        XCTAssertEqual(groups.pinned.map(\.id), ["pin"])
        XCTAssertEqual(groups.replies.map(\.id), ["reply"])
        XCTAssertEqual(groups.recent.map(\.id), ["later"])
        XCTAssertEqual(groups.settled.map(\.id), ["done"])
    }

    func testDaybookRequiresAnUnambiguousQuestionOnTheCurrentRun() {
        let server = UUID()
        var detail = T3ThreadDetail(threadId: "ferry", title: nil, status: "running",
                                    latestRunId: "r1", messages: [], projectId: "p")
        detail.activeRunId = "r1"
        detail.pendingRequestCount = 1
        XCTAssertNil(DaybookRequest(detail, serverID: server), "An approval alone is not a question")
        detail.pendingQuestionRequestIds = ["q"]
        XCTAssertNotNil(DaybookRequest(detail, serverID: server))
        detail.pendingRequestCount = 2
        XCTAssertNil(DaybookRequest(detail, serverID: server))
        detail.pendingRequestCount = nil
        detail.pendingQuestionRequestIds = ["q", "q2"]
        XCTAssertNil(DaybookRequest(detail, serverID: server))
        detail.pendingQuestionRequestIds = ["q"]
        detail.activeRunId = "r2"
        XCTAssertNil(DaybookRequest(detail, serverID: server))
        detail.activeRunId = nil
        XCTAssertNil(DaybookRequest(detail, serverID: server))
        detail.activeRunId = "r1"
        detail.runStatuses = ["r1": "interrupted"]
        XCTAssertNil(DaybookRequest(detail, serverID: server))
    }

    @MainActor private func daybook(_ scenario: String) async throws
        -> (VoiceSessionController, DaybookRequest, T3PendingQuestion, String) {
        let host = "daybook-\(scenario)-\(UUID().uuidString.lowercased()).invalid"
        let (controller, _) = try fixture(host: host)
        addTeardownBlock { OfflineMCP.clearRecordedCalls(for: host) }
        await controller.refreshWorkspace()
        let chat = controller.chat
        let row = try XCTUnwrap(chat.assistantThreads.first)
        let request = try XCTUnwrap(chat.daybookRequest(for: row))
        await chat.loadQuestion(request.key, requestID: request.requestID)
        let question = try XCTUnwrap(chat.runStates[request.key]?.question)
        return (controller, request, question, host)
    }

    @MainActor func testDaybookAnswerSendsOnceAndRefreshesTheBadgeWithoutOpeningChat() async throws {
        let (controller, request, question, host) = try await daybook("answer")
        let chat = controller.chat
        let today = try XCTUnwrap(chat.todayRoute)
        chat.drafts[today] = "Unsent draft"
        XCTAssertEqual(chat.actionableCount, 1)
        XCTAssertEqual(question.daybookPrompt?.options, ["9:10 AM", "11:40 AM"])
        let spoken = controller.voice.briefingText(for: try XCTUnwrap(chat.assistantThreads.first), preview: "Old reply")
        XCTAssertTrue(spoken.contains("Which ferry"))
        XCTAssertFalse(spoken.contains("Old reply"))
        let secondTap = Task { await chat.answerFromDaybook(request, question: question, option: "11:40 AM") }
        await chat.answerFromDaybook(request, question: question, option: "11:40 AM")
        await secondTap.value
        XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "respond" }.count, 1)
        XCTAssertEqual(chat.runStates[request.key]?.lastOutcome, .answered)
        XCTAssertTrue(chat.daybookConfirmation?.contains("11:40 AM") == true)
        XCTAssertNil(chat.runStates[request.key]?.question)
        XCTAssertEqual(chat.actionableCount, 0)
        XCTAssertEqual(chat.runningAssistantThreads.map(\.id), ["ferry"])
        XCTAssertEqual(chat.drafts[today], "Unsent draft")
        XCTAssertNil(chat.chatRoute)
    }

    @MainActor func testDaybookDoesNotSendReplacedQuestionsOrChangedChoices() async throws {
        for scenario in ["replaced", "changed"] {
            let (controller, request, question, host) = try await daybook(scenario)
            let chat = controller.chat
            await chat.answerFromDaybook(request, question: question, option: "11:40 AM")
            XCTAssertFalse(OfflineMCP.recordedCalls(for: host).contains("respond"))
            XCTAssertEqual(chat.runStates[request.key]?.lastOutcome, .stale)
            if scenario == "changed" {
                XCTAssertEqual(chat.runStates[request.key]?.question?.daybookPrompt?.options, ["9:10 AM", "12:30 PM"])
            } else {
                XCTAssertEqual(chat.daybookRequests["ferry"]?.requestID, "replacement")
            }
            XCTAssertEqual(chat.actionableCount, 1)
        }
    }

    @MainActor func testDaybookNeverReplaysAnAnswerWhenTheListLagsOrTheReceiptIsMissing() async throws {
        for scenario in ["lag", "unconfirmed"] {
            let (controller, request, question, host) = try await daybook(scenario)
            let chat = controller.chat
            await chat.answerFromDaybook(request, question: question, option: "11:40 AM")
            await chat.answerFromDaybook(request, question: question, option: "11:40 AM")
            XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "respond" }.count, 1)
            XCTAssertEqual(chat.actionableCount, 1, "The badge follows the host's thread list")
            if scenario == "lag" {
                XCTAssertNil(chat.daybookRequest(for: try XCTUnwrap(chat.assistantThreads.first)))
                XCTAssertNotNil(chat.daybookConfirmation)
            } else {
                XCTAssertEqual(chat.runStates[request.key]?.lastOutcome, .unconfirmed)
                XCTAssertNil(chat.daybookConfirmation)
                XCTAssertNotNil(chat.runControlFeedback)
            }
        }
    }

    @MainActor func testDaybookLeavesFormsInActivityAndRejectsAnOldServerOrUnknownOption() async throws {
        let (controller, form, questions, formHost) = try await daybook("form")
        XCTAssertNil(questions.daybookPrompt)
        await controller.chat.answerFromDaybook(form, question: questions, option: "11:40 AM")
        XCTAssertFalse(OfflineMCP.recordedCalls(for: formHost).contains("respond"))

        let (other, request, question, host) = try await daybook("switch")
        let chat = other.chat
        await chat.answerFromDaybook(request, question: question, option: "1:00 PM")
        chat.resetForActivation()
        await chat.answerFromDaybook(request, question: question, option: "11:40 AM")
        XCTAssertTrue(chat.daybookRequests.isEmpty)
        XCTAssertFalse(OfflineMCP.recordedCalls(for: host).contains("respond"))
    }

    @MainActor func testColdLaunchSelectsChatWithoutOpeningThread() throws {
        let (controller, _) = try fixture()
        XCTAssertEqual(controller.selectedTab, .chat)
        XCTAssertNil(controller.chat.chatRoute)
    }

    @MainActor func testThreadLinkAndNotificationSelectChatAndPreserveDetailAcrossTabs() async throws {
        let (controller, server) = try fixture()
        let url = try XCTUnwrap(URL(string: "\(T3OAuthClient.defaultCallbackScheme)://thread/garden"))
        controller.handleDeepLink(url)
        let route = ChatRoute(serverID: server.id, destination: .thread("garden"))
        XCTAssertEqual(controller.selectedTab, .chat)
        XCTAssertEqual(controller.chat.chatRoute, route)
        await controller.chat.loadChat(route)
        controller.chat.drafts[route] = "Pears"
        controller.selectedTab = .routines
        controller.selectedTab = .chat
        XCTAssertEqual(controller.chat.chatRoute, route)
        XCTAssertEqual(controller.chat.activeChatDetail?.threadId, "garden")
        XCTAssertEqual(controller.chat.drafts[route], "Pears")

        controller.selectedTab = .routines
        controller.notificationManager.onOpenThread?(server.id, "next")
        XCTAssertEqual(controller.selectedTab, .chat)
        XCTAssertEqual(controller.chat.chatRoute, ChatRoute(serverID: server.id, destination: .thread("next")))
    }

    @MainActor func testTodayAfterRolloverLeavesYesterdayAccessibleAsHistory() throws {
        let (controller, _) = try fixture()
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: Date()))
        controller.chat.assistantThreads = [T3ThreadSummary(id: "old", title: DailyStreamNaming.todayTitle(for: yesterday))]
        controller.chat.openThreadInChat("old")
        controller.selectedTab = .routines
        controller.selectedTab = .chat
        XCTAssertEqual(controller.chat.chatRoute?.destination, .thread("old"))
        controller.chat.openTodayStream()
        XCTAssertEqual(controller.chat.chatRoute?.destination, .today)

        controller.selectedTab = .routines
        controller.chat.assistantThreads.append(T3ThreadSummary(id: "current", title: DailyStreamNaming.todayTitle()))
        controller.chat.openTodayStream()
        XCTAssertEqual(controller.selectedTab, .chat)
        XCTAssertEqual(controller.chat.chatRoute?.destination, .thread("current"))
    }
}

private final class LockedSetupStore: SecretStoreProtocol, @unchecked Sendable {
    private let store = InMemorySecretStore()
    func save(_ data: Data, forKey key: String) throws { try store.save(data, forKey: key) }
    func load(forKey key: String) throws -> Data? { try store.load(forKey: key) }
    func delete(forKey key: String) throws { try store.delete(forKey: key) }
    func deleteAll() throws { throw URLError(.noPermissionsToReadFile) }
}

extension VoiceSessionControllerTests {
    @MainActor func testSetupResumesOnFirstInstallAndPreservesUpgrades() throws {
        let (controller, server) = try fixture()
        let defaults = controller.connection.defaults
        let make = { @MainActor in
            VoiceSessionController(secretStore: controller.connection.secretStore, defaults: defaults)
        }
        XCTAssertEqual(controller.connection.panel, .setup)
        controller.connection.saveSettings(controller.connection.settings)
        XCTAssertEqual(make().connection.panel, .setup)
        controller.connection.leaveSetup()
        XCTAssertNil(make().connection.panel)
        defaults.removeObject(forKey: "vela.setup.inProgress")
        let upgraded = make()
        XCTAssertEqual(upgraded.connection.activeInstance, server)
        XCTAssertNil(upgraded.connection.panel)
        upgraded.connection.reopenSetup()
        XCTAssertEqual(make().connection.panel, .setup)
        upgraded.handleDeepLink(try XCTUnwrap(URL(string: "vela://thread/booking")))
        XCTAssertNil(upgraded.connection.panel)
        XCTAssertEqual(upgraded.chat.chatRoute?.destination, .thread("booking"))
        upgraded.connection.reopenSetup()
        upgraded.notificationManager.onOpenThread?(server.id, "from-alert")
        XCTAssertNil(upgraded.connection.panel)
        XCTAssertEqual(upgraded.chat.chatRoute?.destination, .thread("from-alert"))
    }

    @MainActor func testDirectConnectionVerifiesOnceAndPreservesTab() async throws {
        for tab in [AssistantTab.chat, .tasks, .routines] {
            let (controller, original) = try fixture()
            let connection = controller.connection
            connection.removeInstance(original)
            connection.leaveSetup()
            controller.selectedTab = tab
            connection.startConnection()
            XCTAssertEqual(connection.panel, .connect)
            XCTAssertFalse(connection.defaults.bool(forKey: "vela.setup.inProgress"))

            let host = "connect-\(UUID().uuidString.lowercased()).invalid"
            defer { OfflineMCP.clearRecordedCalls(for: host) }
            let server = T3InstanceConfig(name: host, baseURLString: "https://\(host)", authMode: .bearerToken)
            _ = try connection.saveServer(server, replacing: nil, token: "fixture")
            try await waitUntil { connection.panel == nil && connection.assistantProjectId == "p" }
            XCTAssertEqual(connection.workspaceCheck, .ready("p"))
            XCTAssertEqual(controller.selectedTab, tab)
            XCTAssertNil(controller.chat.chatRoute)
            XCTAssertTrue(controller.chat.drafts.isEmpty)
            XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "t3_project_list" }.count, 1)
        }
    }

    @MainActor func testDirectConnectionWaitsForOAuthBeforeCheckingWorkspace() async throws {
        let (controller, original) = try fixture()
        let connection = controller.connection
        connection.removeInstance(original)
        connection.startConnection()
        let server = T3InstanceConfig(name: "Pairing", baseURLString: "https://pairing.invalid")
        _ = try connection.saveServer(server, replacing: nil, token: nil)
        XCTAssertFalse(connection.isActiveInstanceConnected)
        XCTAssertEqual(connection.panel, .connect)

        try connection.oauthClient.saveState(.init(tokens: .init(accessToken: "fixture")), for: server.id)
        connection.activate(server)
        try await waitUntil { connection.panel == nil }
        XCTAssertEqual(connection.workspaceCheck, .ready("p"))
        XCTAssertNil(controller.chat.chatRoute)
    }

    @MainActor func testDirectConnectionKeepsEditorForCorrectionAndIgnoresDismissedFlow() async throws {
        let (controller, original) = try fixture()
        let connection = controller.connection
        connection.removeInstance(original)
        connection.startConnection()
        var server = original
        server.assistantWorkspaceTitle = "Absent"
        _ = try connection.saveServer(server, replacing: nil, token: "fixture")
        try await waitUntil { connection.workspaceCheck == .scratch }
        XCTAssertEqual(connection.panel, .connect)
        server.assistantWorkspaceTitle = "Assistant"
        _ = try connection.saveServer(server, replacing: server.id, token: nil)
        try await waitUntil { connection.panel == nil }
        XCTAssertEqual(connection.workspaceCheck, .ready("p"))
        XCTAssertEqual(connection.instances.count, 1)

        connection.removeInstance(server)
        connection.startConnection()
        _ = try connection.saveServer(server, replacing: nil, token: "fixture")
        connection.panel = .settings
        try await waitUntil { connection.assistantProjectId == "p" }
        XCTAssertEqual(connection.panel, .settings)
    }

    @MainActor func testSetupVerifiesWorkspaceAndOnlyStagesDraft() async throws {
        let (controller, server) = try fixture()
        XCTAssertEqual(controller.connection.workspaceCheck, .checking)
        await controller.connection.checkSetup()
        XCTAssertEqual(controller.connection.workspaceCheck, .ready("p"))
        XCTAssertNil(controller.chat.chatRoute)
        controller.chat.openSetupDraft()
        let today = ChatRoute(serverID: server.id, destination: .today)
        XCTAssertEqual(controller.chat.chatRoute, today)
        XCTAssertEqual(controller.chat.drafts[today], "What can you help me with today?")
        XCTAssertNil(controller.connection.panel)
        controller.chat.drafts[today] = "My own text"
        controller.connection.reopenSetup()
        await controller.connection.checkSetup()
        controller.chat.openSetupDraft()
        XCTAssertEqual(controller.chat.drafts[today], "My own text")
        XCTAssertTrue(controller.chat.pending.isEmpty)
        XCTAssertTrue(controller.chat.watchedThreads.isEmpty)
        XCTAssertTrue(controller.routinesStore.routines.isEmpty)
    }

    @MainActor func testFirstReplyUsesEditedPromptOnTheSelectedWorkspace() async throws {
        let (controller, server) = try fixture()
        await controller.connection.checkSetup()
        controller.chat.openSetupDraft()
        let today = try XCTUnwrap(controller.chat.chatRoute)
        XCTAssertTrue(controller.chat.pending.isEmpty)
        controller.chat.submit("My edited greeting", to: today)
        let expected = ChatRoute(serverID: server.id, destination: .thread("welcome"))
        try await waitUntil { controller.chat.chatRoute == expected && controller.chat.activeChatDetail?.messages.last?.text == "Test reply" }
        XCTAssertEqual(controller.chat.watchedThreads.count, 1)
        XCTAssertTrue(controller.chat.pending.isEmpty)
        XCTAssertTrue(controller.chat.drafts.isEmpty)
        try await waitUntil { !controller.connection.providerCapabilities.isEmpty && controller.routinesStore.routinesError != nil }
    }

    @MainActor func testSetupHandlesMissingOrDuplicateProjectAndDeniedAccess() async throws {
        let (controller, _) = try fixture()
        controller.connection.instances[0].assistantWorkspaceTitle = "Absent"
        await controller.connection.checkSetup()
        XCTAssertEqual(controller.connection.workspaceCheck, .scratch)
        controller.chat.openSetupDraft()
        XCTAssertEqual(controller.chat.chatRoute?.destination, .today)
        let match = WorkspaceCheck.match("A", in: [.init(id: "1", title: "a"), .init(id: "2", title: "A")])
        XCTAssertEqual(match, .ambiguous)
        XCTAssertFalse(match.canChat)
        XCTAssertEqual(WorkspaceCheck.failure(T3MCPError.httpError(403, "Private body")), .denied)
        XCTAssertEqual(WorkspaceCheck.failure(URLError(.notConnectedToInternet)), .unavailable)
    }

    @MainActor func testOldSetupResultCannotApproveNewSelection() async throws {
        let (controller, _) = try fixture()
        let other = T3InstanceConfig(name: "Other", baseURLString: "https://other.invalid")
        controller.connection.instances.append(other)
        async let checking: Void = controller.connection.checkSetup()
        await Task.yield()
        controller.connection.selectInstance(other)
        await controller.connection.checkSetup()
        await checking
        XCTAssertEqual(controller.connection.workspaceCheck, .signedOut)
        controller.chat.openSetupDraft()
        XCTAssertNil(controller.chat.chatRoute)
    }

    @MainActor func testResetWipesServersAndSecretsAcrossRelaunch() async throws {
        let (controller, server) = try fixture()
        let defaults = controller.connection.defaults
        let second = T3InstanceConfig(name: "Other", baseURLString: "https://other.invalid")
        controller.connection.instances.append(second)
        try controller.connection.oauthClient.saveState(.init(tokens: .init(accessToken: "test")), for: second.id)
        try controller.connection.secretStore.saveString("old", forKey: "vela.mail.service.orphan")
        controller.connection.openAIAPIKey = "sample"
        controller.connection.settings.language = .estonian
        controller.connection.saveSettings(controller.connection.settings)
        controller.connection.leaveSetup()
        defaults.set(true, forKey: "unrelated")
        defaults.set("old", forKey: "vela.mail.scope.orphan")
        let route = ChatRoute(serverID: server.id, destination: .thread("slow"))
        controller.chat.openThreadInChat("slow")
        controller.chat.drafts[route] = "Private"
        controller.chat.pending[route] = .init(text: "Unsent", model: nil, destination: .new)
        let reading = Task { await controller.chat.loadChat(route) }
        try await waitUntil { controller.chat.isLoadingChat }
        controller.resetLocalState()
        await reading.value
        XCTAssertEqual(controller.connection.panel, .setup)
        XCTAssertFalse(controller.connection.resetIncomplete)
        XCTAssertNil(controller.chat.activeChatDetail)
        XCTAssertNil(controller.chat.chatRoute)
        XCTAssertTrue(controller.connection.instances.isEmpty)
        XCTAssertTrue(controller.chat.pending.isEmpty)
        XCTAssertTrue(controller.chat.drafts.isEmpty)
        XCTAssertNil(controller.connection.oauthClient.loadBearerToken(for: server.id))
        XCTAssertNil(controller.connection.oauthClient.loadState(for: second.id))
        XCTAssertNil(try controller.connection.secretStore.load(forKey: "vela.mail.service.orphan"))
        XCTAssertNil(defaults.object(forKey: "vela.mail.scope.orphan"))
        XCTAssertTrue(defaults.bool(forKey: "unrelated"))
        XCTAssertEqual(controller.connection.openAIAPIKey, "")
        let reopened = VoiceSessionController(secretStore: controller.connection.secretStore, defaults: defaults)
        XCTAssertNil(reopened.connection.activeInstance)
        XCTAssertEqual(reopened.connection.settings.language, .englishUS)
        XCTAssertEqual(reopened.connection.panel, .setup)
        let next = T3InstanceConfig(name: "Next", baseURLString: "https://next.invalid", authMode: .bearerToken)
        _ = try controller.connection.saveServer(next, replacing: nil, token: "next")
        try await waitUntil { controller.connection.assistantProjectId == "p" && !controller.chat.isRefreshingWorkspace }
        await controller.connection.checkSetup()
        XCTAssertEqual(controller.connection.workspaceCheck, .ready("p"))
        XCTAssertEqual(controller.connection.activeInstance, next)
        XCTAssertTrue(controller.chat.drafts.isEmpty)
    }

    @MainActor func testResetFailureBlocksOldCredentialsUntilRetry() throws {
        let (fixture, _) = try fixture()
        let store = LockedSetupStore()
        fixture.connection.saveSettings(fixture.connection.settings)
        let controller = VoiceSessionController(secretStore: store, defaults: fixture.connection.defaults)
        controller.connection.openAIAPIKey = "old"
        controller.resetLocalState()
        XCTAssertTrue(controller.connection.resetIncomplete)
        let resumed = VoiceSessionController(secretStore: store, defaults: fixture.connection.defaults)
        XCTAssertEqual(resumed.connection.panel, .setup)
        XCTAssertTrue(resumed.connection.resetIncomplete)
        XCTAssertTrue(resumed.connection.openAIAPIKey.isEmpty)
        XCTAssertTrue(resumed.connection.instances.isEmpty)
        XCTAssertThrowsError(try resumed.connection.saveServer(try XCTUnwrap(fixture.connection.activeInstance), replacing: nil, token: "new"))
        let unlocked = VoiceSessionController(secretStore: InMemorySecretStore(), defaults: fixture.connection.defaults)
        unlocked.resetLocalState()
        XCTAssertFalse(unlocked.connection.resetIncomplete)
        XCTAssertEqual(unlocked.connection.panel, .setup)
    }

    @MainActor func testRunningThreadWithApprovalAppearsOnceAndClearsAfterReview() async throws {
        let (controller, server) = try fixture()
        let chat = controller.chat
        let summary = T3ThreadSummary(id: "approval", title: "Test", status: "running",
                                      projectId: "p", latestRunId: "r1", pendingRequestCount: 1)
        chat.assistantThreads = [summary]
        XCTAssertEqual(chat.attentionThreads, [summary])
        XCTAssertTrue(chat.runningAssistantThreads.isEmpty)
        XCTAssertEqual(chat.actionableCount, 1)
        chat.openThreadInChat(summary.id)
        var detail = try await controller.connection.mcpClient(for: server).readThread(threadId: summary.id, limit: 12)
        chat.applyChatDetail(detail)
        let review = try XCTUnwrap(chat.pendingReview)
        await chat.previewPendingReview(review)
        let state = try XCTUnwrap(chat.runStates[review.key])
        XCTAssertEqual(state.approvals.first?.approvalText, "Allow this tool?")
        XCTAssertEqual(state.activity?.runtimeMode, .approvalRequired)
        XCTAssertEqual(state.activity?.link?.host, "app.t3.codes")
        detail.itemCount = 15
        chat.applyChatDetail(detail)
        XCTAssertNotEqual(review, chat.pendingReview)
        await chat.previewPendingReview(review)
        XCTAssertTrue(chat.runStates[review.key]?.approvals.isEmpty == true)
        let replacement = try XCTUnwrap(chat.pendingReview)
        await chat.previewPendingReview(replacement)
        XCTAssertEqual(chat.runStates[review.key]?.approvals.count, 1)
        detail.pendingQuestionRequestIds = ["question"]
        chat.applyChatDetail(detail)
        XCTAssertNil(chat.pendingReview)
        XCTAssertTrue(chat.runStates[review.key]?.approvals.isEmpty == true)
        detail.pendingQuestionRequestIds = []
        detail.pendingRequestCount = 0
        chat.applyChatDetail(detail)
        await chat.previewPendingReview(review)
        XCTAssertNil(chat.pendingReview)
        XCTAssertTrue(chat.runStates[review.key]?.approvals.isEmpty == true)
        XCTAssertEqual(chat.runStates[review.key]?.progress.phase, .running)
    }

    @MainActor func testStepPreviewsOnlyLiveWhileActivityIsOpen() async throws {
        let (controller, server) = try fixture()
        let chat = controller.chat
        let key = T3RunKey(serverID: server.id, projectId: "p", threadId: "activity", runId: "r1")
        chat.runStates[key] = RunState(key: key)
        chat.startObservingActivityRun(key)
        await chat.refreshRun(key)
        let preview = try XCTUnwrap(chat.runStates[key]?.activity?.items.first?.preview)
        XCTAssertEqual(preview.summary, "example.md")
        XCTAssertEqual(preview.toolName, "sample-library · read_book")
        chat.stopObservingActivityRun(key)
        XCTAssertEqual(chat.runStates[key]?.activity?.items.first?.itemId, "tool")
        XCTAssertNil(chat.runStates[key]?.activity?.items.first?.preview)
        await chat.refreshRun(key)
        XCTAssertNil(chat.runStates[key]?.activity?.items.first?.preview)
    }

    @MainActor func testCentralWatcherPollsActiveActivityRun() async throws {
        let (controller, server) = try fixture()
        let key = T3RunKey(serverID: server.id, projectId: "p", threadId: "welcome", runId: "r1")
        controller.chat.runStates[key] = RunState(key: key)
        controller.chat.startObservingActivityRun(key)
        await controller.pollWatchedThreads()
        XCTAssertNotNil(controller.chat.runStates[key]?.refreshID)
        controller.chat.stopObservingActivityRun(key)
        XCTAssertNil(controller.chat.activeActivityRunKey)
    }

    @MainActor func testTranscriptionPromptHintsExcludeHardcodedPersonalTerms() throws {
        let (controller, _) = try fixture()
        let hints = controller.voice.buildTranscriptionPromptHints()
        XCTAssertEqual(hints, ["T3 Code", "routine", "First"])
    }

    @MainActor func testWatchAudioFallsBackToAppleSpeechWithoutOpenAIKey() async throws {
        let (controller, server) = try fixture()
        controller.connection.openAIAPIKey = ""
        controller.connection.settings.sttEngine = .openAI
        var receivedWAV: Data?
        var receivedLanguage: VoiceLanguage?
        controller.watch.watchAppleSpeechTranscriber = { data, language in
            receivedWAV = data
            receivedLanguage = language
            return "List instances"
        }
        let sampleWAV = WAVEncoder.encodePCM16Mono(samples: [0, 500, -500, 1000], sampleRate: 16_000)
        let header = WatchEnvelopeHeader(
            kind: .voiceAudio,
            requestId: "watch-apple-fallback",
            serverID: server.id,
            languageCode: VoiceLanguage.englishUS.rawValue,
            audioFormat: "wav"
        )
        await controller.watch.processWatchVoiceRequest(WatchEnvelope(header: header, audioData: sampleWAV))
        XCTAssertEqual(receivedWAV, sampleWAV)
        XCTAssertEqual(receivedLanguage, .englishUS)
        XCTAssertEqual(controller.voice.turns.last?.text, "List instances")
    }

    @MainActor func testRejectedOAuthRefreshMarksServerSignedOutWithoutRawError() async throws {
        let suite = "vela.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let secrets = InMemorySecretStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineMCP.self]
        let session = URLSession(configuration: config)
        addTeardownBlock {
            session.invalidateAndCancel()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let host = "host-\(UUID().uuidString.lowercased()).invalid"
        let server = T3InstanceConfig(name: "OAuth Home", baseURLString: "https://\(host)/mcp", authMode: .oauth)
        let controller = VoiceSessionController(secretStore: secrets, session: session, defaults: defaults)
        try controller.connection.oauthClient.saveState(
            PersistedOAuthState(
                metadata: OAuthServerMetadata(
                    issuer: "https://\(host)",
                    authorizationEndpoint: "https://\(host)/oauth/authorize",
                    tokenEndpoint: "https://\(host)/oauth/token",
                    registrationEndpoint: "https://\(host)/oauth/register",
                    revocationEndpoint: nil
                ),
                client: OAuthClientRegistration(clientId: "client-1", clientSecret: nil, redirectUris: ["vela://oauth/callback"]),
                tokens: OAuthTokens(
                    accessToken: "expired-access",
                    refreshToken: nil,
                    expiresIn: 10,
                    obtainedAt: Date().addingTimeInterval(-600)
                )
            ),
            for: server.id
        )
        _ = try controller.connection.saveServer(server, replacing: nil, token: nil)
        XCTAssertTrue(controller.connection.isActiveInstanceConnected)

        await controller.refreshWorkspace()

        XCTAssertFalse(controller.connection.isActiveInstanceConnected)
        XCTAssertTrue(controller.connection.isInstanceSignedOut(server))
        XCTAssertNil(controller.chat.workspaceError)
        XCTAssertEqual(controller.connection.oauthClient.loadState(for: server.id)?.client?.clientId, "client-1")
    }

    @MainActor func testBareNewThreadArmsNextUtteranceWithoutDispatchingOnPhoneAndWatch() async throws {
        let (controller, server) = try fixture()
        let refresh = try expectWatchRefresh(controller)
        let host = try XCTUnwrap(server.mcpURL?.host)
        OfflineMCP.clearRecordedCalls(for: host)
        addTeardownBlock { OfflineMCP.clearRecordedCalls(for: host) }
        controller.connection.openAIAPIKey = ""
        controller.connection.settings.sttEngine = .appleSystem

        // Phone voice route: bare "New thread" sends nothing and flags startsNewConversation.
        let phoneOutput = try await controller.voice.routeVoice(
            "New thread",
            destination: .thread("existing"),
            instance: server,
            settings: controller.connection.settings,
            focus: WatchedThread(instanceId: server.id, instanceName: server.name, threadId: "existing", title: "Existing")
        )
        XCTAssertTrue(phoneOutput.startsNewConversation)
        XCTAssertNil(phoneOutput.threadToWatch)
        XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "t3_thread_launch" || $0 == "t3_thread_send" }, [])

        // Watch relay: bare "New thread" does not launch, arms next Watch request to start a new thread.
        var transcripts = ["New thread", "Plan dinner for Friday"]
        controller.watch.watchAppleSpeechTranscriber = { _, _ in
            transcripts.removeFirst()
        }
        let sampleWAV = WAVEncoder.encodePCM16Mono(samples: [0, 500, -500, 1000], sampleRate: 16_000)
        await controller.watch.processWatchVoiceRequest(WatchEnvelope(
            header: WatchEnvelopeHeader(
                kind: .voiceAudio,
                requestId: "watch-arm-1",
                threadId: "existing",
                serverID: server.id,
                languageCode: VoiceLanguage.englishUS.rawValue,
                audioFormat: "wav"
            ),
            audioData: sampleWAV
        ))
        XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "t3_thread_launch" || $0 == "t3_thread_send" }, [])

        await controller.watch.processWatchVoiceRequest(WatchEnvelope(
            header: WatchEnvelopeHeader(
                kind: .voiceAudio,
                requestId: "watch-arm-2",
                threadId: "existing",
                serverID: server.id,
                languageCode: VoiceLanguage.englishUS.rawValue,
                audioFormat: "wav"
            ),
            audioData: sampleWAV
        ))
        XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "t3_thread_launch" || $0 == "t3_thread_send" }, ["t3_thread_launch"])
        await fulfillment(of: [refresh], timeout: 3)
    }

    @MainActor func testEstonianAppleSpeechReportsUnavailableAndSendsNothingToT3() async throws {
        let (controller, server) = try fixture()
        let host = try XCTUnwrap(server.mcpURL?.host)
        OfflineMCP.clearRecordedCalls(for: host)
        addTeardownBlock { OfflineMCP.clearRecordedCalls(for: host) }

        controller.connection.openAIAPIKey = ""
        controller.connection.settings.language = .estonian
        controller.connection.settings.sttEngine = .appleSystem
        controller.connection.settings.ttsEngine = .appleSystem
        controller.voice.speechEngine.appleRecognitionSupportChecker = { $0 != .estonian }
        controller.voice.speechEngine.appleSynthesisSupportChecker = { $0 != .estonian }

        // Voice Mode immediately reports unavailable and does not start a session or send to T3.
        controller.voice.isVoiceOverlayPresented = true
        await controller.voice.startHandsFreeSession()
        XCTAssertFalse(controller.voice.isSessionActive)
        XCTAssertEqual(controller.voice.recovery, .speechSettings)
        if case .error(let message) = controller.voice.state {
            XCTAssertTrue(message.contains("OpenAI"))
        } else {
            XCTFail("Expected error state for unsupported Estonian Apple speech, got \(controller.voice.state)")
        }
        XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "t3_thread_launch" || $0 == "t3_thread_send" }, [])

        // Watch relay also rejects Estonian Apple speech without calling the transcriber or T3.
        var transcriberCalled = false
        controller.watch.watchAppleSpeechTranscriber = { _, _ in
            transcriberCalled = true
            return "should not run"
        }
        let sampleWAV = WAVEncoder.encodePCM16Mono(samples: [0, 500, -500, 1000], sampleRate: 16_000)
        await controller.watch.processWatchVoiceRequest(WatchEnvelope(
            header: WatchEnvelopeHeader(
                kind: .voiceAudio,
                requestId: "watch-et-unsupported",
                serverID: server.id,
                languageCode: VoiceLanguage.estonian.rawValue,
                audioFormat: "wav"
            ),
            audioData: sampleWAV
        ))
        XCTAssertFalse(transcriberCalled)
        XCTAssertEqual(OfflineMCP.recordedCalls(for: host).filter { $0 == "t3_thread_launch" || $0 == "t3_thread_send" }, [])

        // Apple TTS without an Estonian voice reports once and completes without hanging.
        var errors: [SpeechEngineError] = []
        controller.voice.speechEngine.onError = { errors.append($0) }
        var completed = 0
        controller.voice.speechEngine.speak(text: "Tere!", settings: controller.connection.settings, openAIAPIKey: nil) {
            completed += 1
        }
        controller.voice.speechEngine.speak(text: "Teine vastus", settings: controller.connection.settings, openAIAPIKey: nil) {
            completed += 1
        }
        XCTAssertEqual(completed, 2)
        XCTAssertEqual(errors.count, 1)
        if case .missingAppleVoice(.estonian) = errors.first {} else {
            XCTFail("Expected missingAppleVoice(.estonian), got \(String(describing: errors.first))")
        }
        XCTAssertFalse(controller.voice.speechEngine.isSpeaking)
    }

    @MainActor func testAudioInterruptionRouteChangeAndDeactivationLifecycle() async throws {
        final class MockAudioSession: AudioSessionControlling {
            var activeStates: [(Bool, AVAudioSession.SetActiveOptions)] = []
            func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {}
            func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
                activeStates.append((active, options))
            }
        }

        let suite = "vela.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineMCP.self]
        let session = URLSession(configuration: config)
        let mockAudio = MockAudioSession()
        let center = NotificationCenter()
        let engine = SpeechEngine(audioSession: mockAudio, notificationCenter: center)
        let controller = VoiceSessionController(
            secretStore: InMemorySecretStore(),
            session: session,
            defaults: defaults,
            speechEngine: engine
        )
        addTeardownBlock {
            await MainActor.run {
                controller.stopWatcherLoop()
                controller.watch.resetAll()
                controller.chat.resetAll()
            }
            session.invalidateAndCancel()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        // Simulate active hands-free session during speaking, then interruption began & ended without shouldResume.
        controller.voice.isVoiceOverlayPresented = true
        controller.voice.isSessionActive = true
        controller.voice.state = .speaking

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        try await waitUntil { controller.voice.state == .idle }
        XCTAssertFalse(engine.isSpeaking)
        XCTAssertFalse(engine.isRecording)

        // Ending without shouldResume leaves the session paused and deactivates with .notifyOthersOnDeactivation.
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: UInt(0)
            ]
        )
        try await waitUntil { !controller.voice.isSessionActive }
        XCTAssertEqual(controller.voice.state, .idle)
        XCTAssertTrue(mockAudio.activeStates.contains { $0.0 == false && $0.1.contains(.notifyOthersOnDeactivation) })

        // Pause/close Voice Mode deactivates the audio session with .notifyOthersOnDeactivation.
        mockAudio.activeStates.removeAll()
        controller.voice.isSessionActive = true
        controller.voice.closeVoiceMode()
        XCTAssertFalse(controller.voice.isVoiceOverlayPresented)
        XCTAssertFalse(controller.voice.isSessionActive)
        XCTAssertTrue(mockAudio.activeStates.contains { $0.0 == false && $0.1.contains(.notifyOthersOnDeactivation) })

        // Simulated interruption ending WITH .shouldResume triggers a restart attempt (moves out of .idle).
        controller.voice.isVoiceOverlayPresented = true
        controller.voice.isSessionActive = true
        controller.voice.state = .listening
        engine.handleAudioInterruption(type: .began, options: [])
        XCTAssertEqual(controller.voice.state, .idle)
        engine.handleAudioInterruption(type: .ended, options: .shouldResume)
        // Either restarted listening or fell back cleanly if simulator has no mic input, never stuck silent.
        XCTAssertTrue(controller.voice.state == .listening || !controller.voice.isSessionActive)

        // Media services reset does not crash and cleans up active state.
        engine.handleMediaServicesReset()
        XCTAssertFalse(engine.isRecording)
        XCTAssertFalse(engine.isSpeaking)
    }

    @MainActor func testWatchCallbacksWiredAtInitAndBackgroundExpirationHandsOffPendingRequest() async throws {
        let (controller, server) = try fixture()
        let refresh = try expectWatchRefresh(controller)
        // Watch callbacks are wired on controller creation, before onAppAppear.
        XCTAssertTrue(controller.watch.isActivated)
        XCTAssertNotNil(controller.watch.watchBridge.onEnvelopeReceived)

        controller.connection.openAIAPIKey = ""
        controller.connection.settings.sttEngine = .appleSystem
        controller.watch.watchAppleSpeechTranscriber = { _, _ in "Plan dinner for Friday" }

        var sentEnvelopes: [(WatchEnvelope, Bool)] = []
        controller.watch.envelopeSender = { envelope, forceContext in
            sentEnvelopes.append((envelope, forceContext))
        }
        var postedNotifications: [(UUID, String, String, String)] = []
        controller.watch.onPostBackgroundHandoffNotification = { serverID, threadId, title, body in
            postedNotifications.append((serverID, threadId, title, body))
        }

        let sampleWAV = WAVEncoder.encodePCM16Mono(samples: [0, 500, -500, 1000], sampleRate: 16_000)
        await controller.watch.processWatchVoiceRequest(WatchEnvelope(
            header: WatchEnvelopeHeader(
                kind: .voiceAudio,
                requestId: "watch-bg-expire",
                serverID: server.id,
                startsNewThread: true,
                languageCode: VoiceLanguage.englishUS.rawValue,
                audioFormat: "wav"
            ),
            audioData: sampleWAV
        ))
        XCTAssertTrue(controller.watch.hasActiveRequests)

        // Simulate iOS background time expiring mid-request.
        controller.watch.handleBackgroundTaskExpiration()

        XCTAssertFalse(controller.watch.hasActiveRequests)
        let handoff = try XCTUnwrap(sentEnvelopes.last(where: { $0.0.header.kind == .reply }))
        XCTAssertTrue(handoff.1, "Handoff reply must publish via applicationContext")
        XCTAssertEqual(handoff.0.header.requestId, "watch-bg-expire")
        XCTAssertEqual(handoff.0.header.threadId, "dinner-thread")
        XCTAssertTrue(handoff.0.header.replyText?.contains("Open Vela on iPhone") == true)
        XCTAssertEqual(postedNotifications.count, 1)
        XCTAssertEqual(postedNotifications.first?.1, "dinner-thread")
        XCTAssertTrue(controller.chat.watchedThreads.contains { $0.threadId == "dinner-thread" })
        await fulfillment(of: [refresh], timeout: 3)
    }

    @MainActor func testTransientOpenAI503KeepsHandsFreeSessionActiveAndErrorsLocalizeToEstonian() async throws {
        let (controller, _) = try fixture()
        controller.voice.isVoiceOverlayPresented = true
        controller.voice.isSessionActive = true
        controller.voice.state = .transcribing

        // HTTP 503 with "Service Unavailable" in body must NOT stop hands-free listening via string matching.
        let transient = SpeechEngineError.transcription(OpenAIAudioError.httpError(503, "Service Unavailable"))
        XCTAssertTrue(transient.isRecoverable)
        controller.voice.handleSpeechEngineError(transient)
        XCTAssertTrue(controller.voice.isSessionActive)
        XCTAssertNotNil(controller.voice.statusBanner)

        // Non-recoverable error stops the hands-free session cleanly.
        XCTAssertFalse(SpeechEngineError.noMicrophone.isRecoverable)
        XCTAssertFalse(SpeechEngineError.recognizerUnavailable(.estonian).isRecoverable)
        controller.voice.handleSpeechEngineError(.noMicrophone)
        XCTAssertFalse(controller.voice.isSessionActive)
        XCTAssertEqual(controller.voice.recovery, .retry)
        guard case .error = controller.voice.state else { return XCTFail("Missing microphone needs a retry action") }

        // Verify all typed SpeechEngineError cases and key app messages translate to Estonian.
        let sampleError = OpenAIAudioError.httpError(503, "Service Unavailable")
        let typedErrors: [SpeechEngineError] = [
            .noMicrophone,
            .recognizerUnavailable(.estonian),
            .missingAppleVoice(.estonian),
            .missingAPIKeyForVoice,
            .audioConverterFailed,
            .audioSession(sampleError),
            .microphoneStartFailed(sampleError),
            .transcription(sampleError),
            .playback(sampleError)
        ]
        for err in typedErrors {
            let en = err.localizedMessage(language: .englishUS)
            let et = err.localizedMessage(language: .estonian)
            XCTAssertFalse(et.isEmpty)
            XCTAssertNotEqual(en, et, "Missing Estonian localization for \(en)")
        }

        let feedbackKeys: [String.LocalizationValue] = [
            "Allow microphone access in Settings to use Voice Mode.",
            "Speech recognition is restricted on this device.",
            "Allow speech recognition in Settings to transcribe your voice.",
            "Voice transcript",
            "Close Voice Mode",
            "Start listening",
            "Try listening again",
            "Voice & Speech",
            "Type in Chat",
            "The server didn’t confirm the original time zone. Check the trigger and next run.",
            "Task failed.",
            "Needs input.",
            "No reply available.",
            "Finish your current new chat draft first.",
            "Server changed. Review before retrying.",
            "Delivery unconfirmed. Check the conversation before retrying.",
            "Today’s conversation is still opening. Retry shortly.",
            "The chosen model or effort is unavailable. Edit the message and select another model.",
            "The conversation is outside the selected workspace.",
            "Launch was not confirmed.",
            "The reply timed out. Check the conversation on iPhone.",
            "Server changed. Check the original conversation on iPhone.",
            "Check the selected server on iPhone.",
            "Select an existing workspace to manage routines.",
            "Select an existing workspace to create a routine.",
            "Refresh the routine before making changes.",
            "Waiting for the previous routine change.",
            "This routine changed or is blocked. Refresh before resuming.",
            "This routine is blocked or already running.",
            "The scheduler started a run. Refresh to check the outcome.",
            "Paused. The current run is still active.",
            "This prompt is unavailable for Chat.",
            "Open external link?",
            "Actionable tasks",
            "Create actionable tasks",
            "On",
            "Off",
            "Describe what to check in the prompt. Vela adds instructions for reporting tasks from any source. Turning this off keeps existing tasks."
        ]
        for key in feedbackKeys {
            let en = L10n.string(key, language: .englishUS)
            let et = L10n.string(key, language: .estonian)
            XCTAssertFalse(et.isEmpty)
            XCTAssertNotEqual(en, et, "Missing Estonian translation for: \(en)")
        }
    }

    @MainActor func testOpenAIKeySaveFailureIsSurfacedOnConnectionStore() throws {
        final class FailingSaveSecretStore: SecretStoreProtocol, @unchecked Sendable {
            func save(_ data: Data, forKey key: String) throws { throw KeychainError.unhandledStatus(-25291) }
            func load(forKey key: String) throws -> Data? { nil }
            func delete(forKey key: String) throws { throw KeychainError.unhandledStatus(-25291) }
            func deleteAll() throws {}
        }

        let suite = "vela.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let connection = ConnectionStore(secretStore: FailingSaveSecretStore(), defaults: defaults)
        XCTAssertNil(connection.openAIKeySaveError)
        connection.openAIAPIKey = "fixture"
        XCTAssertEqual(
            connection.openAIKeySaveError,
            KeychainError.unhandledStatus(-25291).localizedDescription
        )
    }

    @MainActor func testIdleSilentSyncUsesCachesSkipsUnchangedOpenChatAndBacksOffOnFailure() async throws {
        let suite = "vela.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineMCP.self]
        let session = URLSession(configuration: config)
        let controller = VoiceSessionController(secretStore: InMemorySecretStore(), session: session, defaults: defaults)
        let host = "poll-\(UUID().uuidString.lowercased()).invalid"
        let server = T3InstanceConfig(name: "Poll", baseURLString: "https://\(host)/mcp", authMode: .bearerToken)
        try controller.connection.oauthClient.saveBearerToken("fixture", for: server.id)
        controller.connection.instances = [server]
        controller.connection.activeInstanceId = server.id
        addTeardownBlock {
            await MainActor.run {
                controller.stopWatcherLoop()
                controller.watch.resetAll()
                controller.chat.resetAll()
            }
            OfflineMCP.clearRecordedCalls(for: host)
            session.invalidateAndCancel()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        controller.now = { currentTime }
        controller.connection.now = { currentTime }
        controller.routinesStore.now = { currentTime }

        // Initial non-silent refresh warms project, capabilities, and routines caches.
        await controller.refreshWorkspace(silent: false)
        // Open the thread so activeChatDetail is populated with matching updatedAt/latestRunId.
        controller.chat.openThreadInChat("welcome")
        await controller.chat.loadChat(ChatRoute(serverID: server.id, destination: .thread("welcome")))

        // Silent sync 15s later should ONLY call t3_thread_list — no capabilities, no routines, no open-chat read!
        OfflineMCP.clearRecordedCalls(for: host)
        currentTime = currentTime.addingTimeInterval(15)
        await controller.refreshWorkspace(silent: true)
        XCTAssertEqual(OfflineMCP.recordedCalls(for: host), ["t3_thread_list"])

        // Pull-to-refresh (non-silent) forces capabilities, routines, and open-chat refresh.
        OfflineMCP.clearRecordedCalls(for: host)
        await controller.refreshWorkspace(silent: false)
        let manualCalls = OfflineMCP.recordedCalls(for: host)
        XCTAssertTrue(manualCalls.contains("t3_thread_list"))
        XCTAssertTrue(manualCalls.contains("orchestrator_capabilities"))
        XCTAssertTrue(manualCalls.contains("list_scheduled_tasks"))

        // Advancing 125s (past 2-minute routines TTL, before 10-minute capabilities TTL) refreshes routines only.
        OfflineMCP.clearRecordedCalls(for: host)
        currentTime = currentTime.addingTimeInterval(125)
        await controller.refreshWorkspace(silent: true)
        let afterRoutineTTL = OfflineMCP.recordedCalls(for: host)
        XCTAssertTrue(afterRoutineTTL.contains("t3_thread_list"))
        XCTAssertTrue(afterRoutineTTL.contains("list_scheduled_tasks"))
        XCTAssertFalse(afterRoutineTTL.contains("orchestrator_capabilities"))

        // Advancing another 600s (past 10-minute capabilities TTL) refreshes capabilities too.
        OfflineMCP.clearRecordedCalls(for: host)
        currentTime = currentTime.addingTimeInterval(600)
        await controller.refreshWorkspace(silent: true)
        let afterCapTTL = OfflineMCP.recordedCalls(for: host)
        XCTAssertTrue(afterCapTTL.contains("orchestrator_capabilities"))

        // Unreachable host backs off 15 -> 30 -> 60 seconds and resets on success.
        let downHost = "unreachable-\(UUID().uuidString.lowercased()).invalid"
        let downServer = T3InstanceConfig(name: "Down", baseURLString: "https://\(downHost)/mcp", authMode: .bearerToken)
        try controller.connection.oauthClient.saveBearerToken("fixture", for: downServer.id)
        controller.connection.instances = [server, downServer]
        controller.connection.activeInstanceId = downServer.id

        XCTAssertEqual(controller.currentAutoSyncInterval, 15.0)
        await controller.refreshWorkspace(silent: true)
        XCTAssertEqual(controller.currentAutoSyncInterval, 30.0)
        await controller.refreshWorkspace(silent: true)
        XCTAssertEqual(controller.currentAutoSyncInterval, 60.0)

        // Switching back to reachable server resets backoff on success.
        controller.connection.activeInstanceId = server.id
        await controller.refreshWorkspace(silent: true)
        XCTAssertEqual(controller.currentAutoSyncInterval, 15.0)
    }

    @MainActor func testVoiceBriefingsWatchSpeechAndChatSearchHideTaskBlocksWhilePreservingRawPaginationText() async throws {
        let (controller, server) = try fixture()
        let reportWithBlock = """
        Alex moved the booking deadline to Wednesday at 17:00.

        ```vela-tasks
        {"version": 1, "coverage": "complete", "issues": [], "tasks": [{"source": "gmail", "title": "Confirm booking"}]}
        ```
        """
        let unclosedReport = """
        Invoice due Friday.

        ```vela-tasks
        {"version": 1, "coverage": "complete", "tasks": [{"source": "gmail", "title": "Pay invoice
        """
        let blockOnly = "```vela-tasks\n{\"version\": 1, \"coverage\": \"complete\", \"issues\": [], \"tasks\": []}\n```"

        let ready = T3ThreadSummary(id: "thr_mail", title: "Important Email", status: "completed", projectId: "p")
        let waiting = T3ThreadSummary(id: "thr_wait", title: "Important Email", status: "waiting", projectId: "p")
        let failed = T3ThreadSummary(id: "thr_fail", title: "Important Email", status: "failed", projectId: "p")

        // Spoken briefings strip closed, unclosed, and block-only trailing task blocks.
        XCTAssertEqual(
            controller.voice.briefingText(for: ready, preview: reportWithBlock),
            "Alex moved the booking deadline to Wednesday at 17:00."
        )
        XCTAssertEqual(
            controller.voice.briefingText(for: waiting, preview: unclosedReport),
            "Needs input. Invoice due Friday."
        )
        XCTAssertEqual(controller.voice.briefingText(for: ready, preview: blockOnly), "No reply available.")
        XCTAssertEqual(controller.voice.briefingText(for: waiting, preview: blockOnly), "Needs input.")
        XCTAssertEqual(controller.voice.briefingText(for: failed, preview: reportWithBlock), "Task failed.")

        // Watch speech & reply envelope strip trailing task blocks before TTS or display.
        var sentEnvelopes: [WatchEnvelope] = []
        controller.watch.envelopeSender = { envelope, _ in sentEnvelopes.append(envelope) }
        await controller.watch.sendWatchFinalReply(
            requestId: "req-1",
            threadId: "thr_mail",
            language: .englishUS,
            text: reportWithBlock
        )
        await controller.watch.sendWatchFinalReply(
            requestId: "req-2",
            threadId: "thr_mail",
            language: .estonian,
            text: unclosedReport
        )
        await controller.watch.sendWatchFinalReply(
            requestId: "req-3", threadId: "thr_mail", language: .englishUS, text: blockOnly
        )
        XCTAssertEqual(sentEnvelopes.map(\.header.replyText), [
            "Alex moved the booking deadline to Wednesday at 17:00.",
            "Invoice due Friday.",
            "No reply available."
        ])

        // Local search matches visible prose, not hidden vela-tasks JSON.
        controller.chat.assistantThreads = [ready]
        controller.chat.threadReplyPreviews[ready.id] = reportWithBlock
        XCTAssertEqual(controller.chat.searchSnapshot(for: "Alex").threads.map(\.id), [ready.id])
        XCTAssertTrue(controller.chat.searchSnapshot(for: "vela-tasks").threads.isEmpty)

        // Raw message data and offsets remain intact on activeChatDetail for pagination.
        let truncatedMsg = T3ThreadMessage(
            itemId: "item_1",
            role: "assistant_message",
            text: unclosedReport,
            position: 2,
            runId: "run_1",
            nextTextOffset: unclosedReport.count,
            textTruncated: true
        )
        let route = ChatRoute(serverID: server.id, destination: .thread(ready.id))
        controller.chat.chatRoute = route
        controller.chat.activeChatDetail = T3ThreadDetail(
            threadId: ready.id,
            title: ready.title,
            status: "completed",
            messages: [truncatedMsg],
            projectId: "p"
        )
        XCTAssertEqual(controller.chat.activeChatDetail?.messages.first?.text, unclosedReport)
        XCTAssertEqual(controller.chat.activeChatDetail?.messages.first?.nextTextOffset, unclosedReport.count)
        XCTAssertTrue(controller.chat.activeChatDetail?.messages.first?.isTruncated == true)
        XCTAssertEqual(RoutineTaskExtractor.displayText(from: unclosedReport), "Invoice due Friday.")
    }
}
