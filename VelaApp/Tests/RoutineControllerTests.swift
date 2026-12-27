import Foundation
import XCTest
import VelaCore

final class RoutineControllerTests: XCTestCase {
    @MainActor private func fixture(_ host: SchedulerHost) async throws -> VoiceSessionController {
        let domain = UUID().uuidString.lowercased() + ".invalid"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SchedulerProtocol.self]
        let session = URLSession(configuration: config)
        SchedulerProtocol.hosts[domain] = host
        addTeardownBlock {
            session.invalidateAndCancel()
            await MainActor.run { SchedulerProtocol.hosts[domain] = nil }
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }
        let server = T3InstanceConfig(name: "Test", baseURLString: "https://\(domain)", authMode: .bearerToken)
        defaults.set(try JSONEncoder().encode([server]), forKey: "vela.instances.v1")
        let secrets = InMemorySecretStore()
        try T3OAuthClient(secretStore: secrets, session: session).saveBearerToken("fixture", for: server.id)
        let controller = VoiceSessionController(secretStore: secrets, session: session, defaults: defaults)
        controller.selectedTab = .routines
        await controller.routinesStore.refreshRoutines()
        return controller
    }

    @MainActor private func assertNoChat(_ controller: VoiceSessionController) {
        XCTAssertEqual(controller.selectedTab, .routines)
        XCTAssertNil(controller.chat.chatRoute)
        XCTAssertTrue(controller.chat.drafts.isEmpty)
        XCTAssertTrue(controller.chat.pending.isEmpty)
        XCTAssertTrue(controller.routinesStore.busyRoutines.isEmpty)
    }

    @MainActor func testMissingWorkspaceNeverListsOrCreatesInDefaultProject() async throws {
        let host = SchedulerHost()
        host.workspace = "Other"
        let controller = try await fixture(host)
        XCTAssertNotNil(controller.routinesStore.routinesError)
        XCTAssertNil(controller.connection.assistantProjectId)
        do {
            try await controller.routinesStore.createRoutine(title: "Notes", prompt: "Read", schedule: .init(type: .interval, everyMs: 60000))
            XCTFail("Created outside the assistant workspace")
        } catch { XCTAssertTrue(error.localizedDescription.contains("workspace")) }
        XCTAssertEqual(host.calls, ["t3_project_list", "t3_project_list"])
    }

    @MainActor func testLinkedThreadCannotBeArchivedEvenWhenPaused() async throws {
        let host = SchedulerHost()
        host.row["boundThreadId"] = "checks"
        let controller = try await fixture(host)
        let chat = controller.chat
        chat.onRefreshWorkspace = nil
        let linked = T3ThreadSummary(id: "checks", title: "Notes", projectId: "p", settled: true)
        let other = T3ThreadSummary(id: "other", title: "Notes", projectId: "p", settled: true)
        chat.assistantThreads = [linked, other]
        chat.searchResults = [linked, other]
        chat.openThreadInChat(linked.id)

        XCTAssertFalse(chat.canArchiveThread(linked))
        XCTAssertTrue(chat.canArchiveThread(other))
        await chat.organizeThread(linked.id, action: .archive)
        XCTAssertFalse(host.calls.contains("t3_thread_organize"))
        XCTAssertEqual(chat.activeChatThreadId, linked.id)
        XCTAssertEqual(chat.assistantThreads, [linked, other])
        XCTAssertEqual(chat.searchResults, [linked, other])

        await chat.organizeThread(linked.id, action: .unsettle)
        XCTAssertEqual(chat.summary(for: linked.id)?.settled, false)
        await chat.organizeThread(linked.id, action: .settle)
        XCTAssertEqual(chat.summary(for: linked.id)?.settled, true)
        await chat.organizeThread(other.id, action: .archive)
        XCTAssertEqual(chat.assistantThreads, [linked])
        XCTAssertEqual(chat.searchResults, [linked])

        await controller.routinesStore.deleteRoutine(try XCTUnwrap(controller.routinesStore.routines.last))
        XCTAssertTrue(chat.canArchiveThread(linked))
    }

    @MainActor func testArchiveRechecksForNewRoutineLinkBeforeWriting() async throws {
        let host = SchedulerHost()
        let controller = try await fixture(host)
        let chat = controller.chat
        chat.onRefreshWorkspace = { _ in await controller.routinesStore.refreshRoutines() }
        defer { chat.onRefreshWorkspace = nil }
        let thread = T3ThreadSummary(id: "checks", title: "Renamed", projectId: "p", settled: true)
        chat.searchResults = [thread]
        XCTAssertTrue(chat.canArchiveThread(thread))

        host.row["enabled"] = true
        host.row["boundThreadId"] = thread.id
        await chat.organizeThread(thread.id, action: .archive)
        XCTAssertFalse(host.calls.contains("t3_thread_organize"))
        XCTAssertEqual(chat.searchResults, [thread])
        XCTAssertFalse(chat.canArchiveThread(thread))
    }

    @MainActor func testArchiveStopsWhenRoutineLookupCannotVerifyWorkspace() async throws {
        let host = SchedulerHost()
        let controller = try await fixture(host)
        let chat = controller.chat
        let thread = T3ThreadSummary(id: "checks", title: "Notes", projectId: "p", settled: true)
        chat.assistantThreads = [thread]
        host.row["projectId"] = "other"

        await chat.organizeThread(thread.id, action: .archive)
        XCTAssertFalse(host.calls.contains("t3_thread_organize"))
        XCTAssertEqual(chat.assistantThreads, [thread])
        XCTAssertNotNil(chat.workspaceError)
        XCTAssertTrue(chat.organizing.isEmpty)
    }

    @MainActor func testRunNowTargetsPausedDuplicateOnceAndDoesNotEnableIt() async throws {
        let host = SchedulerHost()
        let controller = try await fixture(host)
        XCTAssertEqual(controller.connection.assistantProjectId, "p")
        XCTAssertEqual(controller.routinesStore.routines.map(\.title), ["Notes", "Notes"])
        let paused = try XCTUnwrap(controller.routinesStore.routines.last)
        XCTAssertEqual(paused.id, "b")
        XCTAssertNil(paused.prompt)
        let received = host.holdNextResponse()
        let run = Task { await controller.routinesStore.runRoutineNow(paused) }
        await fulfillment(of: [received], timeout: 3)
        XCTAssertEqual(controller.routinesStore.busyRoutines, ["b"])
        await controller.routinesStore.runRoutineNow(paused)
        host.release()
        await run.value
        XCTAssertEqual(host.calls, ["t3_project_list", "list_scheduled_tasks", "run_scheduled_task_now", "list_scheduled_tasks"])
        XCTAssertEqual(controller.routinesStore.currentRoutine(paused)?.enabledState, false)
        XCTAssertTrue(controller.routinesStore.routineFeedback["b"]?.contains("started") == true)
        assertNoChat(controller)
    }

    @MainActor func testUnsupportedAndRejectedRunsNeverFallBackToChatEvenWithPrompt() async throws {
        for failure in ["unsupported", "rejected"] {
            let host = SchedulerHost()
            host.runFailure = failure
            let controller = try await fixture(host)
            let row = try XCTUnwrap(controller.routinesStore.routines.last)
            let detail = try await controller.routinesStore.routineDetails(row)
            await controller.routinesStore.runRoutineNow(detail)
            XCTAssertTrue(controller.routinesStore.routineFeedback[row.id]?.contains("scheduler") == true)
            XCTAssertEqual(host.calls.suffix(2), ["run_scheduled_task_now", "list_scheduled_tasks"])
            assertNoChat(controller)
        }
    }

    @MainActor func testPolicyBlocksResumeAndRunBeforeMutation() async throws {
        let host = SchedulerHost()
        host.row["blockedByPolicy"] = "Denied"
        let controller = try await fixture(host)
        let row = try XCTUnwrap(controller.routinesStore.routines.last)
        await controller.routinesStore.toggleRoutine(row)
        XCTAssertTrue(controller.routinesStore.routineFeedback[row.id]?.contains("blocked") == true)
        await controller.routinesStore.runRoutineNow(row)
        XCTAssertTrue(controller.routinesStore.routineFeedback[row.id]?.contains("blocked") == true)
        XCTAssertTrue(host.calls.allSatisfy { ["t3_project_list", "list_scheduled_tasks"].contains($0) })
        assertNoChat(controller)
    }

    @MainActor func testToggleAndDeleteTrustToolSuccessAndRefreshOnce() async throws {
        let host = SchedulerHost()
        let controller = try await fixture(host)
        let row = try XCTUnwrap(controller.routinesStore.routines.last)
        await controller.routinesStore.toggleRoutine(row)
        XCTAssertEqual(controller.routinesStore.currentRoutine(row)?.enabledState, true)
        XCTAssertNil(controller.routinesStore.routineFeedback[row.id])
        XCTAssertEqual(host.calls.suffix(2), ["schedule_task", "list_scheduled_tasks"])
        await controller.routinesStore.deleteRoutine(row)
        XCTAssertEqual(controller.routinesStore.routines.map(\.id), ["a"])
        XCTAssertNil(controller.routinesStore.routineFeedback[row.id])
        XCTAssertEqual(host.calls.suffix(2), ["delete_scheduled_task", "list_scheduled_tasks"])
        XCTAssertTrue(controller.routinesStore.busyRoutines.isEmpty)
    }

    @MainActor func testEditTrustsToolSuccessWithoutPostWriteDetailRead() async throws {
        let host = SchedulerHost()
        let controller = try await fixture(host)
        let row = try XCTUnwrap(controller.routinesStore.routines.last)
        let schedule = T3RoutineSchedule(type: .interval, everyMs: 60000)
        try await controller.routinesStore.updateRoutine(row, title: "Edited", prompt: "Changed", schedule: schedule)
        XCTAssertEqual(host.calls.suffix(2), ["schedule_task", "list_scheduled_tasks"])
        XCTAssertEqual(controller.routinesStore.currentRoutine(row)?.title, "Edited")
        XCTAssertNil(controller.routinesStore.currentRoutine(row)?.prompt)
        let saved = try await controller.routinesStore.routineDetails(row)
        XCTAssertEqual(saved.prompt, "Changed")
        XCTAssertEqual(saved.schedule, schedule)
        XCTAssertEqual(saved.enabledState, false)
    }

    @MainActor func testFixedTimeEditChecksTheZoneReturnedByTheHost() async throws {
        let host = SchedulerHost()
        host.row["schedule"] = ["type": "fixed_time", "timeOfDay": "07:30"]
        host.row["timeZone"] = "Europe/London"
        let controller = try await fixture(host)
        let store = controller.routinesStore
        let row = try XCTUnwrap(store.routines.last)
        var schedule = row.schedule
        schedule.timeOfDay = "08:15"
        try await store.updateRoutine(row, title: nil, prompt: nil, schedule: schedule)
        XCTAssertEqual(store.currentRoutine(row)?.timeZone, "Europe/London")
        XCTAssertEqual(store.currentRoutine(row)?.schedule.timeOfDay, "08:15")
        XCTAssertNil(store.routineFeedback[row.id])

        host.row["timeZone"] = "Europe/Tallinn"
        schedule.timeOfDay = "09:15"
        try await store.updateRoutine(row, title: nil, prompt: nil, schedule: schedule)
        XCTAssertEqual(store.currentRoutine(row)?.timeZone, "Europe/Tallinn")
        XCTAssertNotNil(store.routineFeedback[row.id])
        XCTAssertFalse(host.calls.contains("run_scheduled_task_now"))
    }

    @MainActor func testMissingPromptStaysOnRoutinesAndExplicitChatOnlyStagesDraft() async throws {
        let host = SchedulerHost()
        host.row["prompt"] = nil
        let controller = try await fixture(host)
        let row = try XCTUnwrap(controller.routinesStore.routines.last)
        do {
            _ = try await controller.routinesStore.routineDetails(row)
            XCTFail("Expected a missing prompt error")
        } catch { XCTAssertTrue(error.localizedDescription.contains("prompt")) }
        XCTAssertThrowsError(try controller.routinesStore.prepareRoutineChat(row))
        assertNoChat(controller)
        host.row["prompt"] = "Read notes"
        let detail = try await controller.routinesStore.routineDetails(row)
        try controller.routinesStore.prepareRoutineChat(detail)
        let route = try XCTUnwrap(controller.chat.chatRoute)
        XCTAssertEqual(route.destination, .new)
        XCTAssertEqual(controller.selectedTab, .chat)
        XCTAssertEqual(controller.chat.drafts[route], "Read notes")
        XCTAssertTrue(controller.chat.pending.isEmpty)
        XCTAssertThrowsError(try controller.routinesStore.prepareRoutineChat(detail))
        XCTAssertEqual(controller.chat.drafts[route], "Read notes")
        XCTAssertEqual(host.calls, ["t3_project_list"] + Array(repeating: "list_scheduled_tasks", count: 3))
    }

    @MainActor func testCreateTrustsToolSuccessAndRefreshesOnce() async throws {
        let host = SchedulerHost()
        host.row = [:]
        let controller = try await fixture(host)
        let schedule = T3RoutineSchedule(type: .interval, everyMs: 60000)
        let created = try await controller.routinesStore.createRoutine(title: "Notes", prompt: "Read", schedule: schedule)
        XCTAssertEqual(created.id, "b")
        XCTAssertEqual(created.enabledState, false)
        XCTAssertEqual(host.row["enabled"] as? Bool, false)
        XCTAssertEqual(controller.routinesStore.matchingRoutines(title: " notes ").map { $0.id }, ["a", "b"])
        XCTAssertTrue(controller.routinesStore.matchingRoutines(title: "Other").isEmpty)
        XCTAssertEqual(created.prompt, "Read")
        XCTAssertEqual(controller.routinesStore.routines.map(\.id), ["a", "b"])
        XCTAssertEqual(host.calls.suffix(2), ["schedule_task", "list_scheduled_tasks"])
        assertNoChat(controller)
    }

    @MainActor func testRoutineRunReadsLatestReportAndOpensBoundThreadInChat() async throws {
        let host = SchedulerHost()
        host.row = [:]
        let controller = try await fixture(host)
        let schedule = T3RoutineSchedule(type: .fixedTime, timeOfDay: "07:30", weekdays: [1, 2, 3, 4, 5])
        let saved = try await controller.routinesStore.createRoutine(
            title: "Important Email",
            prompt: "Check recent Gmail conversations for messages that need my reply or action.",
            schedule: schedule
        )
        XCTAssertEqual(saved.enabledState, false)
        XCTAssertEqual(host.row["freshSession"] as? Bool, true)
        XCTAssertEqual(host.row["bindToCurrentThread"] as? Bool, false)

        host.answer = "Booking reply needed by Friday."
        await controller.routinesStore.runRoutineNow(saved)
        await controller.routinesStore.refreshRoutines()
        let row = try XCTUnwrap(controller.routinesStore.routines.last)
        XCTAssertEqual(row.boundThreadId, "checks")
        XCTAssertEqual(row.enabledState, false)

        let runs = try await controller.routinesStore.routineRuns(row)
        let verified = try XCTUnwrap(runs.first)
        XCTAssertEqual(verified.report, "Booking reply needed by Friday.")
        XCTAssertFalse(verified.predatesLatestRun(of: row))
        var updated = row
        for status in ["running", "failed"] {
            updated.lastRunStatus = status
            XCTAssertTrue(verified.predatesLatestRun(of: updated))
        }
        XCTAssertEqual(host.calls.filter { $0 == "run_scheduled_task_now" }.count, 1)

        await controller.routinesStore.toggleRoutine(row)
        XCTAssertEqual(controller.routinesStore.routines.last?.enabledState, true)

        controller.chat.openThreadInChat(try XCTUnwrap(row.boundThreadId))
        XCTAssertEqual(controller.selectedTab, .chat)
        XCTAssertEqual(controller.chat.chatRoute?.destination, .thread("checks"))
        XCTAssertTrue(controller.chat.drafts.isEmpty)
        XCTAssertTrue(controller.chat.pending.isEmpty)
    }

    @MainActor func testAnyRoutinePromptCanRunAndEnableWithoutClientGating() async throws {
        let host = SchedulerHost()
        host.row["title"] = "Important Email"
        host.row["prompt"] = "Check inbox and summarize updates."
        host.answer = "Gmail unavailable right now."
        let controller = try await fixture(host)
        let row = try XCTUnwrap(controller.routinesStore.routines.last)

        await controller.routinesStore.runRoutineNow(row)
        XCTAssertTrue(host.calls.contains("run_scheduled_task_now"))
        await controller.routinesStore.toggleRoutine(try XCTUnwrap(controller.routinesStore.routines.last))
        XCTAssertEqual(controller.routinesStore.routines.last?.enabledState, true)
        assertNoChat(controller)
    }

    @MainActor func testLateDetailIsDiscardedAfterServerSwitch() async throws {
        let host = SchedulerHost()
        let controller = try await fixture(host)
        let row = try XCTUnwrap(controller.routinesStore.routines.last)
        let received = host.holdNextResponse()
        let detail = Task { try await controller.routinesStore.routineDetails(row) }
        await fulfillment(of: [received], timeout: 3)
        let other = T3InstanceConfig(name: "Other", baseURLString: "https://other.invalid", authMode: .bearerToken)
        controller.connection.instances.append(other)
        controller.connection.selectInstance(other)
        host.release()
        do {
            _ = try await detail.value
            XCTFail("Returned the previous server’s prompt")
        } catch is CancellationError {}
        XCTAssertTrue(controller.routinesStore.routines.isEmpty)
        XCTAssertNil(controller.connection.assistantProjectId)
        XCTAssertTrue(controller.chat.drafts.isEmpty)
    }

    @MainActor func testRoutineTemplatesDefaultActionableTasksOnlyForActionReviewAndKeepSchedulesPaused() async throws {
        let host = SchedulerHost()
        host.row = [:]
        let controller = try await fixture(host)

        // Blank new routine defaults actionable tasks off.
        var blank = RoutineEditorDraft(existing: nil)
        XCTAssertFalse(blank.createActionableTasks)
        XCTAssertFalse(blank.hasChanges)
        XCTAssertFalse(blank.canSaveContent)

        // Typing "Action Review" manually never implicitly flips the toggle on.
        blank.title = "Action Review"
        blank.prompt = "Check my inbox."
        XCTAssertFalse(blank.createActionableTasks)
        XCTAssertEqual(blank.decoratedPrompt, "Check my inbox.")

        let presets = RoutineTemplate.presets(language: .englishUS)
        let morning = try XCTUnwrap(presets.first { $0.kind == .morningBrief })
        let review = try XCTUnwrap(presets.first { $0.kind == .actionReview })
        let weekly = try XCTUnwrap(presets.first { $0.kind == .weeklyReview })

        XCTAssertFalse(morning.createsActionableTasks)
        XCTAssertTrue(review.createsActionableTasks)
        XCTAssertFalse(weekly.createsActionableTasks)

        // Switching from Action Review to Morning Brief or Weekly Review resets to briefing-only.
        var draft = RoutineEditorDraft(existing: nil)
        draft.applyTemplate(review)
        XCTAssertTrue(draft.createActionableTasks)
        XCTAssertTrue(RoutineTaskPromptContract.hasContract(draft.decoratedPrompt))
        draft.applyTemplate(morning)
        XCTAssertFalse(draft.createActionableTasks)
        XCTAssertFalse(RoutineTaskPromptContract.hasContract(draft.decoratedPrompt))
        draft.applyTemplate(weekly)
        XCTAssertFalse(draft.createActionableTasks)
        XCTAssertFalse(RoutineTaskPromptContract.hasContract(draft.decoratedPrompt))

        // Saving the Action Review template creates a paused routine with one exact suffix.
        draft.applyTemplate(review)
        let savedRoutine = try await controller.routinesStore.saveRoutineDraft(draft)
        let created = try XCTUnwrap(savedRoutine)
        XCTAssertEqual(created.enabledState, false)
        XCTAssertEqual(host.lastScheduleTaskArgs?["enabled"] as? Bool, false)
        let savedPrompt = try XCTUnwrap(host.lastScheduleTaskArgs?["prompt"] as? String)
        XCTAssertTrue(RoutineTaskPromptContract.hasContract(savedPrompt))
        XCTAssertEqual(RoutineTaskPromptContract.strip(savedPrompt), review.prompt)
        assertNoChat(controller)
    }

    @MainActor func testToggleOnlyOptInRepeatedEditsUnrelatedEditsAndOptOutPreserveTriggerAndEnabledState() async throws {
        let host = SchedulerHost()
        let basePrompt = "Check recent Gmail conversations for messages that need my reply. Do not modify mail."
        host.row = [
            "scheduledTaskId": "b",
            "projectId": "p",
            "title": "Inbox Triage",
            "enabled": true,
            "prompt": basePrompt,
            "timeZone": "Europe/Tallinn",
            "schedule": ["type": "fixed_time", "timeOfDay": "08:00", "weekdays": [1, 3, 5]]
        ]
        let controller = try await fixture(host)
        let store = controller.routinesStore

        // Load saved prompt via the detail read (inventory row omits prompt).
        let inventoryRow = try XCTUnwrap(store.routines.last)
        XCTAssertNil(inventoryRow.prompt)
        let detail = try await store.routineDetails(inventoryRow)
        var draft = RoutineEditorDraft(existing: detail)
        XCTAssertEqual(draft.prompt, basePrompt)
        XCTAssertFalse(draft.createActionableTasks)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertNil(draft.updatePayload)

        // 1. Toggle-only opt-in saves only prompt and leaves trigger + enabled untouched.
        draft.createActionableTasks = true
        XCTAssertTrue(draft.hasChanges)
        XCTAssertTrue(draft.canSaveContent)
        XCTAssertEqual(draft.updatePayload, .init(
            title: nil,
            prompt: RoutineTaskPromptContract.decorate(basePrompt, enabled: true),
            schedule: nil
        ))
        _ = try await store.saveRoutineDraft(draft)
        XCTAssertNil(host.lastScheduleTaskArgs?["title"])
        XCTAssertNil(host.lastScheduleTaskArgs?["schedule"])
        XCTAssertNil(host.lastScheduleTaskArgs?["enabled"])
        XCTAssertEqual(host.row["enabled"] as? Bool, true)
        XCTAssertEqual((host.row["schedule"] as? JSON)?["timeOfDay"] as? String, "08:00")
        let afterOptIn = try await store.routineDetails(try XCTUnwrap(store.routines.last))
        XCTAssertEqual(afterOptIn.prompt, RoutineTaskPromptContract.decorate(basePrompt, enabled: true))

        // 2. Reopening splits exact suffix cleanly with no spurious changes.
        var secondDraft = RoutineEditorDraft(existing: afterOptIn)
        XCTAssertEqual(secondDraft.prompt, basePrompt)
        XCTAssertTrue(secondDraft.createActionableTasks)
        XCTAssertFalse(secondDraft.hasChanges)

        // 3. Unrelated title-only edit keeps saved prompt (and suffix) untouched.
        secondDraft.title = "Priority Inbox"
        XCTAssertTrue(secondDraft.hasChanges)
        XCTAssertEqual(secondDraft.updatePayload, .init(title: "Priority Inbox", prompt: nil, schedule: nil))
        _ = try await store.saveRoutineDraft(secondDraft)
        XCTAssertNil(host.lastScheduleTaskArgs?["prompt"])
        XCTAssertNil(host.lastScheduleTaskArgs?["schedule"])
        XCTAssertNil(host.lastScheduleTaskArgs?["enabled"])
        let afterRename = try await store.routineDetails(try XCTUnwrap(store.routines.last))
        XCTAssertEqual(afterRename.title, "Priority Inbox")
        XCTAssertEqual(afterRename.prompt, RoutineTaskPromptContract.decorate(basePrompt, enabled: true))

        // 4. Repeated prompt edits with toggle ON never duplicate the suffix.
        var thirdDraft = RoutineEditorDraft(existing: afterRename)
        thirdDraft.prompt = "Check VIP Gmail threads only."
        _ = try await store.saveRoutineDraft(thirdDraft)
        let afterEdit1 = try await store.routineDetails(try XCTUnwrap(store.routines.last))
        XCTAssertEqual(afterEdit1.prompt, RoutineTaskPromptContract.decorate("Check VIP Gmail threads only.", enabled: true))

        var fourthDraft = RoutineEditorDraft(existing: afterEdit1)
        fourthDraft.prompt = "Check VIP Gmail threads and bookings." + RoutineTaskPromptContract.v1Suffix
        _ = try await store.saveRoutineDraft(fourthDraft)
        let afterEdit2 = try await store.routineDetails(try XCTUnwrap(store.routines.last))
        let expectedOnce = RoutineTaskPromptContract.decorate("Check VIP Gmail threads and bookings.", enabled: true)
        XCTAssertEqual(afterEdit2.prompt, expectedOnce)
        XCTAssertEqual(
            afterEdit2.prompt?.components(separatedBy: "[Vela Tasks v1]").count,
            2,
            "Contract suffix must appear exactly once after repeated saves"
        )

        // 5. Toggle-only opt-out removes instructions while keeping schedule & enabled state unchanged.
        var optOutDraft = RoutineEditorDraft(existing: afterEdit2)
        XCTAssertTrue(optOutDraft.createActionableTasks)
        optOutDraft.createActionableTasks = false
        XCTAssertTrue(optOutDraft.hasChanges)
        XCTAssertEqual(optOutDraft.updatePayload, .init(
            title: nil,
            prompt: "Check VIP Gmail threads and bookings.",
            schedule: nil
        ))
        _ = try await store.saveRoutineDraft(optOutDraft)
        XCTAssertNil(host.lastScheduleTaskArgs?["title"])
        XCTAssertNil(host.lastScheduleTaskArgs?["schedule"])
        XCTAssertNil(host.lastScheduleTaskArgs?["enabled"])
        XCTAssertEqual(host.row["enabled"] as? Bool, true)
        let afterOptOut = try await store.routineDetails(try XCTUnwrap(store.routines.last))
        XCTAssertEqual(afterOptOut.prompt, "Check VIP Gmail threads and bookings.")
        XCTAssertFalse(RoutineTaskPromptContract.hasContract(try XCTUnwrap(afterOptOut.prompt)))
        assertNoChat(controller)
    }

    @MainActor func testEditedPromptRetainsMarkdownAndCustomTrigger() throws {
        let routine = T3ScheduledRoutine(id: "m", title: "Mail", prompt: "Read mail",
                                         enabled: true, schedule: .init(type: .interval, everyMs: 1_234_000))
        var draft = RoutineEditorDraft(existing: routine)
        draft.prompt = "    Indented example\n\nCheck email.  \n"
        draft.createActionableTasks = true
        let update = try XCTUnwrap(draft.updatePayload)
        XCTAssertNil(update.schedule)
        XCTAssertEqual(update.prompt, draft.prompt + RoutineTaskPromptContract.v1Suffix)
        draft.createActionableTasks = false
        XCTAssertEqual(draft.updatePayload?.prompt, draft.prompt)
    }

    @MainActor func testMissingSavedPromptBlocksEditingAndStrippingRoutineChatDraft() async throws {
        let host = SchedulerHost()
        let basePrompt = "Summarize urgent client emails without modifying mail."
        host.row["prompt"] = RoutineTaskPromptContract.decorate(basePrompt, enabled: true)
        let controller = try await fixture(host)
        let store = controller.routinesStore

        // Inventory row has nil prompt: draft refuses to save or clobber server prompt.
        let inventoryRow = try XCTUnwrap(store.routines.last)
        XCTAssertNil(inventoryRow.prompt)
        var missingDraft = RoutineEditorDraft(existing: inventoryRow)
        XCTAssertTrue(missingDraft.isPromptMissing)
        missingDraft.createActionableTasks = true
        missingDraft.title = "Attempted overwrite"
        XCTAssertFalse(missingDraft.hasChanges)
        XCTAssertFalse(missingDraft.canSaveContent)
        XCTAssertNil(missingDraft.updatePayload)
        let callsBefore = host.calls.count
        let missingResult = try await store.saveRoutineDraft(missingDraft)
        XCTAssertNil(missingResult)
        XCTAssertEqual(host.calls.count, callsBefore)

        // Suffix-only prompt cannot be staged into Chat.
        var suffixOnly = try await store.routineDetails(inventoryRow)
        suffixOnly.prompt = RoutineTaskPromptContract.v1Suffix
        XCTAssertThrowsError(try store.prepareRoutineChat(suffixOnly))
        assertNoChat(controller)

        // Valid opted-in detail stages the clean prompt (without v1Suffix) as an ordinary unsent Chat draft.
        let detail = try await store.routineDetails(inventoryRow)
        try store.prepareRoutineChat(detail)
        let route = try XCTUnwrap(controller.chat.chatRoute)
        XCTAssertEqual(controller.selectedTab, .chat)
        XCTAssertEqual(route.destination, .new)
        XCTAssertEqual(controller.chat.drafts[route], basePrompt)
        XCTAssertFalse(controller.chat.drafts[route]?.contains("vela-tasks") == true)
        XCTAssertTrue(controller.chat.pending.isEmpty)
    }
}

private typealias JSON = [String: Any]

@MainActor
private final class SchedulerHost {
    var workspace = "Assistant"
    var row: JSON = ["scheduledTaskId": "b", "projectId": "p", "title": "Notes", "enabled": false, "prompt": "Read notes"]
    var applyWrites = true
    var answer: String?
    var runFailure: String?
    var calls: [String] = []
    var lastScheduleTaskArgs: JSON?
    private var gate: XCTestExpectation?
    private var resume: (() -> Void)?

    func holdNextResponse() -> XCTestExpectation {
        let received = XCTestExpectation(description: "Scheduler received request")
        gate = received
        return received
    }

    func release() {
        gate = nil
        resume?()
        resume = nil
    }

    func respond(_ body: JSON, send: @escaping (JSON) -> Void) {
        let params = body["params"] as? JSON
        guard let tool = params?["name"] as? String else { return send(["result": JSON()]) }
        let args = params?["arguments"] as? JSON ?? [:]
        calls.append(tool)
        var payload: JSON = [:]
        switch tool {
        case "t3_project_list":
            payload["projects"] = [["id": "p", "title": workspace]]
        case "list_scheduled_tasks":
            XCTAssertEqual(args["projectId"] as? String, "p")
            if let id = args["scheduledTaskId"] as? String {
                XCTAssertEqual(id, "b")
                payload["tasks"] = [row]
            } else {
                let first: JSON = ["scheduledTaskId": "a", "projectId": "p", "title": "Notes", "enabled": true]
                payload["tasks"] = row.isEmpty ? [first] : [first, row]
            }
        case "run_scheduled_task_now":
            XCTAssertEqual(args["taskId"] as? String, "b")
            if runFailure == "unsupported" { return send(["error": ["code": -32601, "message": "Method not found"]]) }
            if runFailure == "rejected" {
                return send(["result": ["isError": true, "content": [["type": "text", "text": "Permission denied"]]]])
            }
            if answer != nil {
                row["boundThreadId"] = "checks"
                row["lastRunStatus"] = "succeeded"
            }
            payload = ["taskId": "b", "threadId": row["boundThreadId"] ?? "started"]
        case "t3_thread_organize":
            payload = ["sequence": 1]
        case "t3_thread_read":
            XCTAssertEqual(args["threadId"] as? String, "checks")
            let run = String(calls.filter { $0 == "run_scheduled_task_now" }.count)
            payload["thread"] = ["threadId": "checks", "projectId": "p"]
            payload["recentRuns"] = [["runId": run, "status": "completed"]]
            let common: JSON = ["sourceThreadId": "checks", "visibility": "local", "status": "completed", "runId": run]
            payload["items"] = [
                common.merging(["position": 1, "type": "user_message", "messageId": "scheduled-task-message:b:1:manual"]) { $1 },
                common.merging(["position": 2, "type": "assistant_message", "text": answer ?? ""]) { $1 }
            ]
        case "schedule_task" where args["scheduledTaskId"] == nil:
            lastScheduleTaskArgs = args
            XCTAssertEqual(args["projectId"] as? String, "p")
            payload = ["scheduledTaskId": applyWrites ? "b" : "missing", "projectId": "p"]
            if applyWrites {
                row = args
                row["scheduledTaskId"] = "b"
            }
        case "schedule_task":
            lastScheduleTaskArgs = args
            XCTAssertEqual(args["scheduledTaskId"] as? String, "b")
            XCTAssertEqual(args["projectId"] as? String, "p")
            if applyWrites {
                for key in ["enabled", "title", "prompt", "schedule"] where args[key] != nil { row[key] = args[key] }
            }
        case "delete_scheduled_task":
            XCTAssertEqual(args["scheduledTaskId"] as? String, "b")
            if applyWrites { row = [:] }
        default: XCTFail("Unexpected tool \(tool)")
        }
        let reply: JSON = ["result": ["structuredContent": payload]]
        if let gate {
            self.gate = nil
            resume = { send(reply) }
            gate.fulfill()
        } else { send(reply) }
    }
}

private final class SchedulerProtocol: URLProtocol {
    @MainActor static var hosts: [String: SchedulerHost] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        nonisolated(unsafe) let proto = self
        Task { @MainActor in
            do {
                guard let url = proto.request.url, let host = Self.hosts[url.host ?? ""] else { throw URLError(.badURL) }
                let raw: Any
                if let data = proto.request.httpBody {
                    raw = try JSONSerialization.jsonObject(with: data)
                } else if let stream = proto.request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    raw = try JSONSerialization.jsonObject(with: stream)
                } else { throw URLError(.cannotParseResponse) }
                guard let body = raw as? JSON else { throw URLError(.cannotParseResponse) }
                host.respond(body) { reply in
                    var rpc = reply
                    rpc["jsonrpc"] = "2.0"
                    rpc["id"] = body["id"] ?? 0
                    do {
                        let data = try JSONSerialization.data(withJSONObject: rpc)
                        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                       headerFields: ["Content-Type": "application/json"])!
                        proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                        proto.client?.urlProtocol(proto, didLoad: data)
                        proto.client?.urlProtocolDidFinishLoading(proto)
                    } catch { proto.client?.urlProtocol(proto, didFailWithError: error) }
                }
            } catch { proto.client?.urlProtocol(proto, didFailWithError: error) }
        }
    }
}
