import Foundation
import os
import XCTest
import VelaCore

final class RoutineTaskControllerTests: XCTestCase {
    @MainActor
    func testAppIconBadgeTracksOpenCountAndClearsWhenDisabledOrEmpty() {
        let notifications = NotificationManager()
        notifications.updateTaskBadge(openCount: 3, enabled: true)
        XCTAssertEqual(notifications.taskBadgeCount, 3)
        notifications.updateTaskBadge(openCount: 3, enabled: false)
        XCTAssertEqual(notifications.taskBadgeCount, 0)
        notifications.updateTaskBadge(openCount: 1, enabled: true)
        XCTAssertEqual(notifications.taskBadgeCount, 1)
        notifications.updateTaskBadge(openCount: 0, enabled: true)
        XCTAssertEqual(notifications.taskBadgeCount, 0)
    }

    // MARK: - Fixtures

    @MainActor
    private final class TestHarness {
        let controller: VoiceSessionController
        let server: T3InstanceConfig
        let defaults: UserDefaults
        let secrets: InMemorySecretStore
        let session: URLSession
        let persistence: ControllableTaskPersistence
        let fileURL: URL
        let host: TaskHistoryHost
        private(set) var controllers: [VoiceSessionController]

        init(
            controller: VoiceSessionController,
            server: T3InstanceConfig,
            defaults: UserDefaults,
            secrets: InMemorySecretStore,
            session: URLSession,
            persistence: ControllableTaskPersistence,
            fileURL: URL,
            host: TaskHistoryHost
        ) {
            self.controller = controller
            self.server = server
            self.defaults = defaults
            self.secrets = secrets
            self.session = session
            self.persistence = persistence
            self.fileURL = fileURL
            self.host = host
            self.controllers = [controller]
        }

        func reinstantiate(
            secretStore: SecretStoreProtocol? = nil,
            persistence overridePersistence: (any RoutineTaskPersistence)? = nil
        ) -> VoiceSessionController {
            let instance = VoiceSessionController(
                secretStore: secretStore ?? secrets,
                session: session,
                defaults: defaults,
                routineTaskPersistence: overridePersistence ?? persistence
            )
            controllers.append(instance)
            return instance
        }

        func shutDown() async {
            for c in controllers {
                c.stopWatcherLoop()
                c.connection.instances = []
                c.connection.activate(nil)
                c.watch.resetAll()
                c.chat.resetAll()
            }
            for c in controllers {
                await c.waitForPendingReset()
                await c.routineTasks.waitForPendingWrites()
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while controllers.contains(where: { $0.chat.isRefreshingWorkspace || $0.routinesStore.isRefreshingRoutines }) {
                if ContinuousClock.now >= deadline { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            await Task.yield()
        }
    }

    @MainActor
    private func makeHarness(
        origin: String? = nil,
        token: String = "secret-bearer-token-alpha",
        verifyWorkspace: Bool = true,
        sharedHost: TaskHistoryHost? = nil
    ) throws -> TestHarness {
        let domain = origin ?? (UUID().uuidString.lowercased() + ".invalid")
        let suite = "vela.tasktests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-task-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = tempDir
            .appendingPathComponent("Vela", isDirectory: true)
            .appendingPathComponent("routine-tasks-v1.json", isDirectory: false)
        let persistence = ControllableTaskPersistence(backing: FileRoutineTaskPersistence(fileURL: fileURL))

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TaskHistoryProtocol.self]
        let session = URLSession(configuration: config)
        let host = sharedHost ?? TaskHistoryHost()
        TaskHistoryProtocol.hosts[domain] = host

        let secrets = InMemorySecretStore()
        let server = T3InstanceConfig(
            name: "Primary",
            baseURLString: "https://\(domain)",
            authMode: .bearerToken,
            assistantWorkspaceTitle: "Assistant"
        )
        defaults.set(try JSONEncoder().encode([server]), forKey: "vela.instances.v1")
        defaults.set(server.id.uuidString, forKey: "vela.activeInstanceId.v1")
        try T3OAuthClient(secretStore: secrets, session: session).saveBearerToken(token, for: server.id)

        let controller = VoiceSessionController(
            secretStore: secrets,
            session: session,
            defaults: defaults,
            routineTaskPersistence: persistence
        )
        if verifyWorkspace {
            controller.connection.assistantProjectId = "p"
        }

        let harness = TestHarness(
            controller: controller,
            server: server,
            defaults: defaults,
            secrets: secrets,
            session: session,
            persistence: persistence,
            fileURL: fileURL,
            host: host
        )

        addTeardownBlock {
            await MainActor.run {
                TaskHistoryProtocol.hosts[domain] = nil
            }
            await harness.shutDown()
            session.invalidateAndCancel()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        return harness
    }

    private func makeObservation(
        routineId: String = "r-email",
        projectId: String = "p",
        boundThreadId: String = "t-bound",
        runId: String,
        ordinal: Int,
        promptPosition: Int,
        findings: [RoutineTaskFinding],
        coverage: RoutineTaskCoverage = .complete,
        issues: [String] = [],
        rawProse: String? = "PRIVATE_RAW_REPORT_PROSE_NEVER_PERSIST"
    ) -> T3RoutineRunObservation {
        T3RoutineRunObservation(
            routineId: routineId,
            projectId: projectId,
            boundThreadId: boundThreadId,
            runId: runId,
            ordinal: ordinal,
            promptPosition: promptPosition,
            assistantPosition: promptPosition + 1,
            assistantItemId: "item-\(runId)",
            status: "completed",
            startedAt: "2026-12-20T07:30:00Z",
            completedAt: "2026-12-20T07:31:00Z",
            manual: false,
            isLatestRun: true,
            presentationProse: rawProse,
            outcome: .extracted(RoutineTaskEnvelope(
                version: 1,
                coverage: coverage,
                issues: issues,
                tasks: findings
            ))
        )
    }

    private func makeFinding(
        index: Int = 0,
        threadId: String = "11111111111111d1",
        keyRaw: String = "11111111111111d2:confirm_booking",
        title: String = "Confirm the booking with Alex",
        summary: String? = "Reply by Friday at 17:00.",
        dueAtRaw: String? = "2026-12-25T17:00:00+02:00",
        revision: String? = "11111111111111d2",
        sourceURL: String? = "https://mail.google.com/mail/u/0/#inbox/11111111111111d1",
        action: RoutineTaskAction? = .draftReply
    ) throws -> RoutineTaskFinding {
        RoutineTaskFinding(
            itemIndex: index,
            source: try XCTUnwrap(RoutineTaskSource(rawValue: "gmail")),
            threadId: threadId,
            key: try XCTUnwrap(RoutineTaskObligationKey(rawValue: keyRaw)),
            title: title,
            summary: summary,
            dueAt: dueAtRaw.flatMap(RoutineTaskDueDate.parse),
            revision: revision,
            sourceURL: sourceURL.flatMap(RoutineTaskExtractor.validatedSourceURL),
            action: action
        )
    }

    private func history(_ number: Int, gap: Bool = false) throws -> T3RoutineHistoryResult {
        let run = makeObservation(runId: "run-\(number)", ordinal: number,
                                  promptPosition: number * 2, findings: [try makeFinding()])
        let missing = T3RoutineHistoryCursor(runId: "old", ordinal: 1)
        return T3RoutineHistoryResult(
            routineId: run.routineId, projectId: run.projectId, boundThreadId: run.boundThreadId,
            observations: [run], nextCursor: run.cursor, latestRunId: run.runId,
            historyGap: gap ? T3RoutineHistoryGap(missingCursor: missing) : nil
        )
    }

    @MainActor
    func testOlderHistoryCannotRewindCursorOrEraseGap() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        try await store.commitHistoryResult(history(60, gap: true))
        let newest = try history(61)
        try await store.commitHistoryResult(newest)
        _ = try? await store.commitHistoryResult(history(59))
        let reloaded = h.reinstantiate()
        reloaded.connection.assistantProjectId = "p"
        XCTAssertEqual(reloaded.routineTasks.cursor(for: "r-email", boundThreadId: "t-bound"), newest.nextCursor)
        XCTAssertNotNil(reloaded.routineTasks.historyGap(for: "r-email", boundThreadId: "t-bound"))
        XCTAssertEqual(reloaded.routineTasks.outcome(for: "r-email", boundThreadId: "t-bound")?.runId, "run-61")
    }

    @MainActor
    func testUnreadableStoreIsNeverOverwrittenByImportsOrCompaction() async throws {
        let h = try makeHarness()
        try await h.controller.routineTasks.commitHistoryResult(history(1))
        let original = try Data(contentsOf: h.fileURL)
        for invalid in ["{", #"{"version":222,"scopes":[]}"#] {
            let bytes = Data(invalid.utf8)
            try bytes.write(to: h.fileURL)
            let reloaded = h.reinstantiate()
            reloaded.connection.assistantProjectId = "p"
            let store = reloaded.routineTasks
            XCTAssertNotNil(store.persistenceError)
            _ = try? await store.commitHistoryResult(history(2))
            try? await store.compact()
            XCTAssertEqual(try Data(contentsOf: h.fileURL), bytes)
            try original.write(to: h.fileURL)
            try await store.commitHistoryResult(history(2))
            XCTAssertNil(store.persistenceError)
            XCTAssertEqual(store.openBadgeCount, 1)
        }
    }

    @MainActor
    func testCompactionCannotRestoreClearedAccountOnDisk() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        try await store.commitHistoryResult(history(1))
        let oldAccount = try XCTUnwrap(store.activeScope?.accountId)
        let entered = h.persistence.holdNextSave()
        let cleanup = Task { try await store.compact() }
        await fulfillment(of: [entered], timeout: 3)
        h.controller.connection.clearAccountState(h.server.id)
        h.persistence.releaseHeldSave()
        _ = try? await cleanup.value
        await store.waitForPendingWrites()
        let data = try Data(contentsOf: h.fileURL)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(oldAccount))
    }

    @MainActor
    func testRelaunchFinishesInterruptedAccountPurge() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        try await store.commitHistoryResult(history(1))
        let accountID = try XCTUnwrap(store.activeScope?.accountId)
        h.persistence.failNextSave(with: TestStorageError.diskFull)
        h.controller.connection.clearAccountState(h.server.id)
        await store.waitForPendingWrites()
        XCTAssertNotNil(store.persistenceError)
        let staleBytes = try Data(contentsOf: h.fileURL)
        XCTAssertTrue(String(decoding: staleBytes, as: UTF8.self).contains(accountID))

        let relaunched = h.reinstantiate()
        relaunched.connection.assistantProjectId = "p"
        XCTAssertEqual(relaunched.routineTasks.openBadgeCount, 0)
        await relaunched.routineTasks.waitForPendingWrites()
        let cleanedBytes = try Data(contentsOf: h.fileURL)
        XCTAssertFalse(String(decoding: cleanedBytes, as: UTF8.self).contains(accountID))
    }

    @MainActor
    func testDraftChangesDuringSaveSurviveAndMismatchedReceiptCannotLink() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        try await store.commitHistoryResult(history(1))
        let id = try XCTUnwrap(store.tasks(in: .open).first?.identity)
        let entered = h.persistence.holdNextSave()
        let write = Task { try await store.commitHistoryResult(history(2)) }
        await fulfillment(of: [entered], timeout: 3)
        store.stageDraft(identity: id, version: 1)
        h.persistence.releaseHeldSave()
        _ = try await write.value
        XCTAssertEqual(store.task(for: id)?.draftVersion, 1)
        _ = try? await store.recordPendingLaunch(identity: id, submittedVersion: 2, clientRequestId: "stale")
        XCTAssertNil(store.pendingLaunch(for: id))
        try await store.abandonPendingLaunch(identity: id, clientRequestId: "stale")
        try await store.recordPendingLaunch(identity: id, submittedVersion: 1, clientRequestId: "active")
        _ = try? await store.confirmThreadLaunch(identity: id, threadId: "wrong", submittedVersion: 1,
                                                clientRequestId: "cancelled")
        XCTAssertNil(store.task(for: id)?.linkedThreadId)
        XCTAssertEqual(store.pendingLaunch(for: id)?.clientRequestId, "active")
        try await store.confirmThreadLaunch(identity: id, threadId: "correct", submittedVersion: 1,
                                            clientRequestId: "active")
        XCTAssertEqual(store.task(for: id)?.linkedThreadId, "correct")
        XCTAssertNil(store.pendingLaunch(for: id))
    }

    // MARK: - 1. Default File Path & Atomic Persistence

    func testDefaultFilePathTargetsApplicationSupportVela() {
        let url = FileRoutineTaskPersistence.defaultFileURL()
        let components = url.pathComponents
        XCTAssertGreaterThanOrEqual(components.count, 3)
        XCTAssertEqual(components.suffix(3), ["Application Support", "Vela", "routine-tasks-v1.json"])
    }

    // MARK: - 2. Re-instantiation, Excluded Data & Zero MCP Writes on Local Triage

    @MainActor
    func testReinstantiationPersistsDecisionsOutcomesCursorsLinksAndReceiptsWithoutSensitiveOrEphemeralData() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        h.controller.connection.openAIAPIKey = "never-persist-fixture"

        let routine = T3ScheduledRoutine(
            id: "r-email",
            title: "Important Email",
            prompt: nil,
            enabled: true,
            schedule: .init(type: .fixedTime, timeOfDay: "07:30"),
            projectId: "p",
            boundThreadId: "t-bound"
        )
        h.host.replyText = """
        PRIVATE_RAW_REPORT_SENTINEL: Alex sent a private message about the venue.

        ```vela-tasks
        {
          "version": 1,
          "coverage": "complete",
          "issues": [],
          "tasks": [
            {
              "source": "gmail",
              "threadId": "11111111111111d1",
              "key": "11111111111111d2:confirm_booking",
              "title": "Confirm the booking with Alex",
              "summary": "Deadline is Friday.",
              "dueAt": "2026-12-25T17:00:00+02:00",
              "revision": "11111111111111d2",
              "sourceURL": "https://mail.google.com/mail/u/0/#inbox/11111111111111d1",
              "action": "draft_reply"
            },
            {
              "source": "gmail",
              "threadId": "11111111111111f9",
              "key": "11111111111111fa:review_invoice",
              "title": "Review supplier invoice",
              "summary": "Check VAT total.",
              "dueAt": "2026-12-28",
              "revision": "11111111111111fa",
              "action": "review"
            },
            {
              "source": "gmail",
              "threadId": "11111111111111e0",
              "key": "11111111111111e1:newsletter_mute",
              "title": "Optional newsletter",
              "revision": "11111111111111e1",
              "action": "review"
            }
          ]
        }
        ```
        """

        let history = try await store.ingestRoutineHistory(
            for: routine,
            threadHint: RoutineTaskThreadHint(
                latestRunId: "run-1",
                updatedAt: "2026-12-20T07:31:00Z",
                status: "completed",
                inspectedAt: Date(timeIntervalSince1970: 1_797_751_860)
            )
        )
        XCTAssertEqual(history.observations.count, 1)
        XCTAssertEqual(store.openBadgeCount, 3)
        XCTAssertEqual(store.cursor(for: "r-email", boundThreadId: "t-bound"), T3RoutineHistoryCursor(runId: "run-1", ordinal: 1))
        XCTAssertEqual(store.outcome(for: "r-email", boundThreadId: "t-bound")?.kind, .extracted)
        XCTAssertEqual(store.threadHint(for: "r-email", boundThreadId: "t-bound")?.latestRunId, "run-1")

        let openTasks = store.tasks(in: .open)
        let booking = try XCTUnwrap(openTasks.first { $0.identity.obligationKey.obligationKind == "confirm_booking" })
        let invoice = try XCTUnwrap(openTasks.first { $0.identity.obligationKey.obligationKind == "review_invoice" })
        let newsletter = try XCTUnwrap(openTasks.first { $0.identity.obligationKey.obligationKind == "newsletter_mute" })

        // Stage ephemeral draft + unsent chat draft with attachment bytes.
        let chatRoute = ChatRoute(serverID: h.server.id, destination: .new)
        h.controller.chat.drafts[chatRoute] = "UNSENT_DRAFT_BODY_SENTINEL"
        h.controller.chat.draftAttachments[chatRoute] = [
            try T3Attachment(name: "doc.txt", mimeType: "text/plain", data: Data("ATTACHMENT_BYTES_SENTINEL".utf8))
        ]
        let draftOutcome = store.stageDraft(identity: invoice.identity, version: invoice.version)
        guard case .applied = draftOutcome else { return XCTFail("Expected stageDraft to apply") }
        XCTAssertEqual(store.task(for: invoice.identity)?.draftVersion, 1)
        XCTAssertEqual(store.task(for: invoice.identity)?.hasDraft, true)

        // All local triage & launch receipt persistence must require ZERO MCP calls.
        let mcpCallsBeforeLocalOps = h.host.calls.count
        let receipt = try await store.recordPendingLaunch(
            identity: invoice.identity,
            submittedVersion: invoice.version,
            clientRequestId: "req-invoice-1"
        )
        XCTAssertEqual(receipt.clientRequestId, "req-invoice-1")

        _ = try await store.recordPendingLaunch(
            identity: booking.identity,
            submittedVersion: booking.version,
            clientRequestId: "req-booking-1"
        )
        _ = try await store.confirmThreadLaunch(
            identity: booking.identity,
            threadId: "t-linked-booking",
            submittedVersion: booking.version,
            assumedInitiallyUnsettled: true,
            clientRequestId: "req-booking-1"
        )
        XCTAssertNil(store.pendingLaunch(for: booking.identity))
        XCTAssertEqual(store.tasks(in: .inThread).map(\.identity), [booking.identity])

        _ = try await store.archive(identity: newsletter.identity)
        _ = try await store.settle(identity: booking.identity, displayedVersion: booking.version)
        XCTAssertEqual(h.host.calls.count, mcpCallsBeforeLocalOps, "Local triage and receipt writes must perform zero MCP calls")

        // Verify persisted JSON excludes credentials, raw reports, unsent drafts, draftVersion, and attachment bytes.
        let rawData = try Data(contentsOf: h.fileURL)
        let rawJSON = try XCTUnwrap(String(data: rawData, encoding: .utf8))
        XCTAssertFalse(rawJSON.contains("secret-bearer-token-alpha"))
        XCTAssertFalse(rawJSON.contains("never-persist-fixture"))
        XCTAssertFalse(rawJSON.contains("PRIVATE_RAW_REPORT_SENTINEL"))
        XCTAssertFalse(rawJSON.contains("UNSENT_DRAFT_BODY_SENTINEL"))
        XCTAssertFalse(rawJSON.contains("ATTACHMENT_BYTES_SENTINEL"))
        XCTAssertFalse(rawJSON.contains("draftVersion"))
        XCTAssertTrue(rawJSON.contains("req-invoice-1"))
        XCTAssertTrue(rawJSON.contains("t-linked-booking"))

        // Re-instantiate controller from disk & verify recovery.
        let originalAccountId = h.controller.connection.accountId(for: h.server.id)
        let reloaded = h.reinstantiate()
        XCTAssertEqual(reloaded.connection.accountId(for: h.server.id), originalAccountId)

        // Hidden while workspace is unverified.
        XCTAssertNil(reloaded.routineTasks.activeScope)
        XCTAssertEqual(reloaded.routineTasks.openBadgeCount, 0)
        XCTAssertTrue(reloaded.routineTasks.tasks(in: .open).isEmpty)

        // Visible once workspace is verified.
        reloaded.connection.assistantProjectId = "p"
        XCTAssertEqual(reloaded.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(reloaded.routineTasks.tasks(in: .open).map(\.identity), [invoice.identity])
        XCTAssertNil(reloaded.routineTasks.task(for: invoice.identity)?.draftVersion)
        XCTAssertEqual(reloaded.routineTasks.task(for: invoice.identity)?.hasDraft, false)
        XCTAssertEqual(reloaded.routineTasks.tasks(in: .settled).map(\.identity), [booking.identity])
        XCTAssertEqual(reloaded.routineTasks.tasks(in: .archived).map(\.identity), [newsletter.identity])
        XCTAssertEqual(reloaded.routineTasks.scopedLinks().map(\.threadId), ["t-linked-booking"])
        XCTAssertEqual(reloaded.routineTasks.pendingLaunch(for: invoice.identity)?.clientRequestId, "req-invoice-1")
        XCTAssertEqual(reloaded.routineTasks.cursor(for: "r-email", boundThreadId: "t-bound"), T3RoutineHistoryCursor(runId: "run-1", ordinal: 1))
        XCTAssertEqual(reloaded.routineTasks.outcome(for: "r-email", boundThreadId: "t-bound")?.runId, "run-1")
        XCTAssertEqual(reloaded.routineTasks.threadHint(for: "r-email", boundThreadId: "t-bound")?.latestRunId, "run-1")
    }

    // MARK: - 3. Compaction, Archived Mute Keys & Settled Retention (Never Expire by Age/Count)

    @MainActor
    func testArchivedMuteKeysAndSettledRevisionsSurviveCompactionAndRelaunchWithoutAgeOrCountEviction() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        // Use a date years in the past to verify zero age-based eviction.
        let ancientDate = Date(timeIntervalSince1970: 1_609_459_200) // 2021-01-01T00:00:00Z
        store.now = { ancientDate }

        let totalCount = 60
        var findings: [RoutineTaskFinding] = []
        for idx in 0..<totalCount {
            findings.append(try makeFinding(
                index: idx,
                threadId: "thread\(idx)",
                keyRaw: "msg\(idx):action_\(idx)",
                title: "Task number \(idx) with long display title",
                summary: "Detailed summary for task \(idx)",
                dueAtRaw: "2026-12-25T17:00:00+02:00",
                revision: "rev\(idx)"
            ))
        }
        let obs1 = makeObservation(runId: "run-1", ordinal: 1, promptPosition: 1, findings: findings)
        _ = try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs1], nextCursor: obs1.cursor, latestRunId: "run-1"
        ))
        let allTasks = store.tasks(in: .open)
        XCTAssertEqual(allTasks.count, totalCount)

        // Archive half, settle half.
        let archivedIDs = allTasks.prefix(30).map(\.identity)
        let settledIDs = allTasks.suffix(30).map(\.identity)
        for id in archivedIDs {
            _ = try await store.archive(identity: id)
        }
        for id in settledIDs {
            _ = try await store.settle(identity: id, displayedVersion: 1)
        }
        XCTAssertEqual(store.openBadgeCount, 0)

        try await store.compact()

        // Re-instantiate 5+ years later.
        let reloaded = h.reinstantiate()
        reloaded.connection.assistantProjectId = "p"
        reloaded.routineTasks.now = { Date(timeIntervalSince1970: 1_797_840_000) }

        XCTAssertEqual(reloaded.routineTasks.tasks(in: .archived).count, 30)
        XCTAssertEqual(reloaded.routineTasks.tasks(in: .settled).count, 30)
        XCTAssertEqual(reloaded.routineTasks.openBadgeCount, 0)

        // Verify archived display fields were compacted while identity + revision survived.
        let sampleArchived = try XCTUnwrap(reloaded.routineTasks.task(for: archivedIDs[0]))
        XCTAssertEqual(sampleArchived.title, "")
        XCTAssertNil(sampleArchived.summary)
        XCTAssertNil(sampleArchived.sourceURL)
        XCTAssertEqual(sampleArchived.sourceRevision, "rev0")

        // Re-reporting archived item with a NEW revision and deadline keeps it muted.
        let sampleSettled = try XCTUnwrap(reloaded.routineTasks.task(for: settledIDs[0]))
        let sampleSettledIdx = 30
        let sampleSettledChangedIdx = 31
        let obs2 = makeObservation(
            runId: "run-2",
            ordinal: 2,
            promptPosition: 5,
            findings: [
                try makeFinding(
                    index: 0,
                    threadId: "thread0",
                    keyRaw: "msg0:action_0",
                    title: "Resurfaced archived item",
                    dueAtRaw: "2026-12-23T17:00:00+02:00",
                    revision: "rev0new"
                ),
                // Unchanged settled item must stay settled.
                try makeFinding(
                    index: 1,
                    threadId: "thread\(sampleSettledIdx)",
                    keyRaw: "msg\(sampleSettledIdx):action_\(sampleSettledIdx)",
                    title: "Reworded settled item",
                    dueAtRaw: "2026-12-25T17:00:00+02:00",
                    revision: "rev\(sampleSettledIdx)"
                ),
                // Changed deadline on settled item must reopen as Updated.
                try makeFinding(
                    index: 2,
                    threadId: "thread\(sampleSettledChangedIdx)",
                    keyRaw: "msg\(sampleSettledChangedIdx):action_\(sampleSettledChangedIdx)",
                    title: "Moved deadline",
                    dueAtRaw: "2026-12-23T12:00:00+02:00",
                    revision: "rev\(sampleSettledChangedIdx)new"
                )
            ]
        )
        _ = try await reloaded.routineTasks.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs2], nextCursor: obs2.cursor, latestRunId: "run-2"
        ))

        XCTAssertEqual(reloaded.routineTasks.task(for: archivedIDs[0])?.triageState, .archived)
        XCTAssertEqual(reloaded.routineTasks.task(for: sampleSettled.identity)?.triageState, .settled)
        let reopenedTask = try XCTUnwrap(reloaded.routineTasks.task(for: settledIDs[1]))
        XCTAssertEqual(reloaded.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(reopenedTask.triageState, .open)
        XCTAssertTrue(reopenedTask.isUpdated)
        XCTAssertEqual(reopenedTask.version, 2)
    }

    // MARK: - 4. Failed Writes Remain Retryable

    @MainActor
    func testFailedWritesDoNotAdvanceCursorOrDecisionsAndSucceedOnRetry() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let finding = try makeFinding()
        let obs = makeObservation(runId: "run-1", ordinal: 1, promptPosition: 1, findings: [finding])
        let history = T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs], nextCursor: obs.cursor, latestRunId: "run-1"
        )

        // Inject write failure during history commit.
        h.persistence.failNextSave(with: TestStorageError.diskFull)
        do {
            _ = try await store.commitHistoryResult(history)
            XCTFail("Expected write failure")
        } catch is TestStorageError {}

        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertNil(store.cursor(for: "r-email", boundThreadId: "t-bound"))
        XCTAssertNil(store.outcome(for: "r-email", boundThreadId: "t-bound"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.fileURL.path))

        // Retry succeeds atomically.
        _ = try await store.commitHistoryResult(history)
        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(store.openBadgeCount, 1)
        XCTAssertEqual(store.cursor(for: "r-email", boundThreadId: "t-bound"), obs.cursor)
        XCTAssertEqual(store.outcome(for: "r-email", boundThreadId: "t-bound")?.runId, "run-1")

        let task = try XCTUnwrap(store.tasks(in: .open).first)

        // Inject write failure during pending launch persistence -> must not record receipt.
        h.persistence.failNextSave(with: TestStorageError.diskFull)
        do {
            _ = try await store.recordPendingLaunch(
                identity: task.identity, submittedVersion: task.version, clientRequestId: "req-fail"
            )
            XCTFail("Expected write failure")
        } catch is TestStorageError {}
        XCTAssertNil(store.pendingLaunch(for: task.identity))

        // Inject write failure during settle -> task must remain open and retryable.
        h.persistence.failNextSave(with: TestStorageError.diskFull)
        do {
            _ = try await store.settle(identity: task.identity, displayedVersion: task.version)
            XCTFail("Expected write failure")
        } catch is TestStorageError {}
        XCTAssertEqual(store.openBadgeCount, 1)
        XCTAssertEqual(store.task(for: task.identity)?.triageState, .open)

        // Retry settle succeeds.
        _ = try await store.settle(identity: task.identity, displayedVersion: task.version)
        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertEqual(store.task(for: task.identity)?.triageState, .settled)
    }

    // MARK: - 5. Late Responses Guarded by Active Scope & Workspace Epoch

    @MainActor
    func testLateAsyncReadAndStaleWriteCannotMutateSwitchedOrClearedAccount() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let routine = T3ScheduledRoutine(
            id: "r-email", title: "Important Email", prompt: nil, enabled: true,
            schedule: .init(type: .fixedTime, timeOfDay: "07:30"),
            projectId: "p", boundThreadId: "t-bound"
        )
        h.host.replyText = """
        Summary.

        ```vela-tasks
        {
          "version": 1,
          "coverage": "complete",
          "issues": [],
          "tasks": [
            {
              "source": "gmail",
              "threadId": "11111111111111d1",
              "key": "11111111111111d2:confirm_booking",
              "title": "Late finding",
              "revision": "11111111111111d2"
            }
          ]
        }
        ```
        """

        // Hold t3_thread_read mid-flight, then switch to another server before releasing.
        let received = h.host.holdNextResponse()
        let ingestTask = Task { try await store.ingestRoutineHistory(for: routine) }
        await fulfillment(of: [received], timeout: 3)

        let serverB = T3InstanceConfig(
            name: "Secondary",
            baseURLString: "https://secondary.invalid",
            authMode: .bearerToken
        )
        try h.controller.connection.oauthClient.saveBearerToken("token-b", for: serverB.id)
        h.controller.connection.instances.append(serverB)
        h.controller.connection.selectInstance(serverB)
        h.controller.connection.assistantProjectId = "p"

        h.host.release()
        do {
            _ = try await ingestTask.value
            XCTFail("Expected staleContext rejection for late read")
        } catch let error as RoutineTaskStoreError {
            XCTAssertEqual(error, .staleContext)
        }
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.fileURL.path))

        // Switch back to server A, hold a write mid-flight, clear server A's account, then release write.
        h.controller.connection.selectInstance(h.server)
        h.controller.connection.assistantProjectId = "p"
        let finding = try makeFinding()
        let obs = makeObservation(runId: "run-1", ordinal: 1, promptPosition: 1, findings: [finding])
        let history = T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs], nextCursor: obs.cursor, latestRunId: "run-1"
        )

        let writeEntered = h.persistence.holdNextSave()
        let writeTask = Task { try await store.commitHistoryResult(history) }
        await fulfillment(of: [writeEntered], timeout: 3)

        // Clear account state while write is in flight.
        h.controller.connection.clearAccountState(h.server.id)
        h.persistence.releaseHeldSave()

        do {
            _ = try await writeTask.value
            XCTFail("Expected stale write completion after account clear to fail")
        } catch let error as RoutineTaskStoreError {
            XCTAssertEqual(error, .staleContext)
        }
        await store.waitForPendingWrites()

        // Re-verify server A and confirm stale completion did NOT restore cleared records in memory or on disk.
        h.controller.connection.assistantProjectId = "p"
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertNil(store.cursor(for: "r-email", boundThreadId: "t-bound"))

        let reloaded = h.reinstantiate()
        reloaded.connection.assistantProjectId = "p"
        XCTAssertEqual(reloaded.routineTasks.openBadgeCount, 0)
        XCTAssertNil(reloaded.routineTasks.cursor(for: "r-email", boundThreadId: "t-bound"))
    }

    // MARK: - 6. Two Accounts on Same Origin + Switch and Return + Signed Out / Unverified

    @MainActor
    func testTwoAccountsOnSameOriginAreIsolatedPreservedAcrossSwitchAndHiddenWhenSignedOutOrUnverified() async throws {
        let sharedDomain = UUID().uuidString.lowercased() + ".invalid"
        let h = try makeHarness(origin: sharedDomain, token: "token-account-a")
        let connection = h.controller.connection
        let store = h.controller.routineTasks

        // Add a second server pointing at the EXACT same origin and project title.
        let serverB = T3InstanceConfig(
            name: "Account B",
            baseURLString: "https://\(sharedDomain)",
            authMode: .bearerToken,
            assistantWorkspaceTitle: "Assistant"
        )
        XCTAssertTrue(h.server.hasSameOrigin(as: serverB))
        let savedB = try connection.saveServer(serverB, replacing: nil, token: "token-account-b")
        // Keep server A active and verified first.
        connection.selectInstance(h.server)
        connection.assistantProjectId = "p"

        let accountA = connection.accountId(for: h.server.id)
        let accountB = connection.accountId(for: savedB.id)
        XCTAssertNotEqual(h.server.id, savedB.id)
        XCTAssertNotEqual(accountA, accountB)

        // Commit Task A on Account A.
        let obsA = makeObservation(
            runId: "run-a1", ordinal: 1, promptPosition: 1,
            findings: [try makeFinding(keyRaw: "msgA1:confirm_booking", title: "Account A booking", revision: "msgA1")]
        )
        _ = try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obsA], nextCursor: obsA.cursor, latestRunId: "run-a1"
        ))
        XCTAssertEqual(store.openBadgeCount, 1)
        XCTAssertEqual(store.tasks(in: .open).first?.title, "Account A booking")

        // Unverified state hides data & badge.
        connection.assistantProjectId = nil
        XCTAssertNil(store.activeScope)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertTrue(store.tasks(in: .open).isEmpty)

        // Signed-out state hides data & badge.
        connection.assistantProjectId = "p"
        XCTAssertEqual(store.openBadgeCount, 1)
        connection.oauthClient.clearAuth(for: h.server.id)
        connection.syncAuthState(for: h.server.id)
        XCTAssertNil(store.activeScope)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertTrue(store.tasks(in: .open).isEmpty)

        // Restore token for A (same account still intact in storage because clearAuth alone did not rotate accountId).
        try connection.oauthClient.saveBearerToken("token-account-a", for: h.server.id)
        connection.syncAuthState(for: h.server.id)
        connection.assistantProjectId = "p"
        XCTAssertEqual(store.openBadgeCount, 1)

        // Switch to Account B on the same origin: must NOT see Account A's task.
        connection.selectInstance(savedB)
        XCTAssertNil(store.activeScope)
        XCTAssertEqual(store.openBadgeCount, 0)
        connection.assistantProjectId = "p"
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertTrue(store.tasks(in: .open).isEmpty)

        // Commit two tasks on Account B.
        let obsB = makeObservation(
            runId: "run-b1", ordinal: 1, promptPosition: 1,
            findings: [
                try makeFinding(index: 0, threadId: "tb1", keyRaw: "msgB1:confirm_booking", title: "Account B task 1", revision: "msgB1"),
                try makeFinding(index: 1, threadId: "tb2", keyRaw: "msgB2:review_tax", title: "Account B task 2", revision: "msgB2")
            ]
        )
        _ = try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obsB], nextCursor: obsB.cursor, latestRunId: "run-b1"
        ))
        XCTAssertEqual(store.openBadgeCount, 2)

        // Switch back to Account A and verify Account A's data was preserved.
        connection.selectInstance(h.server)
        connection.assistantProjectId = "p"
        XCTAssertEqual(store.openBadgeCount, 1)
        XCTAssertEqual(store.tasks(in: .open).map(\.title), ["Account A booking"])
        XCTAssertEqual(store.cursor(for: "r-email", boundThreadId: "t-bound")?.runId, "run-a1")

        // Switch back to Account B and verify Account B's data was preserved.
        connection.selectInstance(savedB)
        connection.assistantProjectId = "p"
        XCTAssertEqual(store.openBadgeCount, 2)
        XCTAssertEqual(store.cursor(for: "r-email", boundThreadId: "t-bound")?.runId, "run-b1")

        // Removing Account A purges ONLY Account A while leaving Account B intact across relaunch.
        connection.removeInstance(h.server)
        await store.waitForPendingWrites()
        let reloaded = h.reinstantiate()
        reloaded.connection.selectInstance(savedB)
        reloaded.connection.assistantProjectId = "p"
        XCTAssertEqual(reloaded.routineTasks.openBadgeCount, 2)
        XCTAssertEqual(Set(reloaded.routineTasks.tasks(in: .open).map(\.title)), ["Account B task 1", "Account B task 2"])
    }

    // MARK: - 7. Credential Replacement Rotates Account ID & Purges Data

    @MainActor
    func testCredentialReplacementRotatesAccountIdPurgesAllDataAndRejectsStaleContext() async throws {
        let h = try makeHarness()
        let connection = h.controller.connection
        let store = h.controller.routineTasks
        let originalAccountId = connection.accountId(for: h.server.id)
        let originalContext = try XCTUnwrap(store.captureContext())

        let obs = makeObservation(
            runId: "run-1", ordinal: 1, promptPosition: 1,
            findings: [try makeFinding()]
        )
        _ = try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs], nextCursor: obs.cursor, latestRunId: "run-1"
        ))
        let task = try XCTUnwrap(store.tasks(in: .open).first)
        _ = store.stageDraft(identity: task.identity, version: task.version)
        _ = try await store.recordPendingLaunch(
            identity: task.identity, submittedVersion: task.version, clientRequestId: "req-before-rotate"
        )
        let route = ChatRoute(serverID: h.server.id, destination: .new)
        h.controller.chat.drafts[route] = "Draft before credential replacement"

        // Replace bearer token on the same configured server UUID.
        _ = try connection.saveServer(h.server, replacing: h.server.id, token: "replacement-bearer-token")
        await store.waitForPendingWrites()

        let rotatedAccountId = connection.accountId(for: h.server.id)
        XCTAssertNotEqual(rotatedAccountId, originalAccountId)
        XCTAssertTrue(h.controller.chat.drafts.isEmpty)

        // Verify workspace under new credentials: all old tasks, cursors, drafts, and launches are purged.
        connection.assistantProjectId = "p"
        XCTAssertEqual(store.activeScope?.accountId, rotatedAccountId)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertTrue(store.tasks(in: .open).isEmpty)
        XCTAssertTrue(store.pendingLaunches.isEmpty)
        XCTAssertNil(store.cursor(for: "r-email", boundThreadId: "t-bound"))

        // A stale completion captured under the old account/epoch cannot restore cleared records.
        let lateObs = makeObservation(
            runId: "run-2", ordinal: 2, promptPosition: 5,
            findings: [try makeFinding(keyRaw: "msgLate:confirm_booking", title: "Stale finding")]
        )
        do {
            _ = try await store.commitHistoryResult(
                T3RoutineHistoryResult(
                    routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
                    observations: [lateObs], nextCursor: lateObs.cursor, latestRunId: "run-2"
                ),
                context: originalContext
            )
            XCTFail("Expected staleContext rejection after credential replacement")
        } catch let error as RoutineTaskStoreError {
            XCTAssertEqual(error, .staleContext)
        }
        XCTAssertEqual(store.openBadgeCount, 0)

        // Confirm purge persisted across re-instantiation.
        let reloaded = h.reinstantiate()
        XCTAssertEqual(reloaded.connection.accountId(for: h.server.id), rotatedAccountId)
        reloaded.connection.assistantProjectId = "p"
        XCTAssertEqual(reloaded.routineTasks.openBadgeCount, 0)
        XCTAssertTrue(reloaded.routineTasks.pendingLaunches.isEmpty)
        XCTAssertNil(reloaded.routineTasks.cursor(for: "r-email", boundThreadId: "t-bound"))
    }

    // MARK: - 8. Reset During an In-Flight Write

    @MainActor
    func testResetDuringInFlightWriteSetsMarkerInvalidatesQueuedWritesAndDeletesFileAfterDrain() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let obs = makeObservation(
            runId: "run-1", ordinal: 1, promptPosition: 1,
            findings: [
                try makeFinding(index: 0, threadId: "t1", keyRaw: "m1:first", title: "Task 1", revision: "m1"),
                try makeFinding(index: 1, threadId: "t2", keyRaw: "m2:second", title: "Task 2", revision: "m2")
            ]
        )
        _ = try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs], nextCursor: obs.cursor, latestRunId: "run-1"
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.fileURL.path))
        let tasks = store.tasks(in: .open)
        let first = try XCTUnwrap(tasks.first)
        let second = try XCTUnwrap(tasks.last)

        let savesBefore = h.persistence.saveCount
        let writeEntered = h.persistence.holdNextSave()

        // Start Write #1 (blocked inside persistence.save) and queue Write #2 behind it.
        let write1 = Task { try await store.settle(identity: first.identity, displayedVersion: first.version) }
        await fulfillment(of: [writeEntered], timeout: 3)
        let write2 = Task { try await store.settle(identity: second.identity, displayedVersion: second.version) }
        await Task.yield()

        // Trigger device reset while Write #1 is in flight!
        h.controller.resetLocalState()

        // Marker must be set immediately, setup locked, and memory cleared before Write #1 drains.
        XCTAssertTrue(h.defaults.bool(forKey: ConnectionStore.resetKey))
        XCTAssertTrue(h.controller.connection.resetIncomplete)
        XCTAssertEqual(h.controller.connection.panel, .setup)
        XCTAssertNil(store.activeScope)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertTrue(store.tasks(in: .open).isEmpty)

        // Release Write #1 (which writes bytes to disk) and await reset drain completion.
        h.persistence.releaseHeldSave()
        _ = try? await write1.value
        _ = try? await write2.value
        await h.controller.waitForPendingReset()

        // Write #2 must never have executed persistence.save; Write #1's file must be deleted!
        XCTAssertEqual(h.persistence.saveCount, savesBefore + 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.fileURL.path))
        XCTAssertFalse(h.defaults.bool(forKey: ConnectionStore.resetKey))
        XCTAssertFalse(h.controller.connection.resetIncomplete)
        XCTAssertNil(h.controller.connection.oauthClient.loadBearerToken(for: h.server.id))
    }

    // MARK: - 9. Failed Deletion, Incomplete Reset Skip-Load & Safe Retry After Relaunch

    @MainActor
    func testFailedDeletionSkipsLoadingOnRelaunchAndRecoversSafelyOnRetry() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let obs = makeObservation(
            runId: "run-1", ordinal: 1, promptPosition: 1,
            findings: [try makeFinding()]
        )
        _ = try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs], nextCursor: obs.cursor, latestRunId: "run-1"
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.fileURL.path))

        // Inject file deletion failure during reset.
        h.persistence.shouldFailDelete = true
        h.controller.resetLocalState()

        XCTAssertTrue(h.defaults.bool(forKey: ConnectionStore.resetKey))
        XCTAssertTrue(h.controller.connection.resetIncomplete)
        XCTAssertEqual(h.controller.connection.panel, .setup)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.fileURL.path))

        // Relaunch while reset is incomplete: must SKIP loading the task file and lock setup to Retry.
        let relaunchPersistence = ControllableTaskPersistence(backing: FileRoutineTaskPersistence(fileURL: h.fileURL))
        let relaunched = h.reinstantiate(persistence: relaunchPersistence)
        XCTAssertEqual(relaunchPersistence.loadCount, 0, "Incomplete reset must skip loading routine-tasks-v1.json")
        XCTAssertTrue(relaunched.connection.resetIncomplete)
        XCTAssertEqual(relaunched.connection.panel, .setup)
        XCTAssertNil(relaunched.routineTasks.activeScope)
        XCTAssertEqual(relaunched.routineTasks.openBadgeCount, 0)
        XCTAssertThrowsError(try relaunched.connection.saveServer(h.server, replacing: nil, token: "blocked"))

        // Retry after deletion becomes possible: deletes file and clears resetPending marker.
        relaunched.resetLocalState()
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.fileURL.path))
        XCTAssertFalse(h.defaults.bool(forKey: ConnectionStore.resetKey))
        XCTAssertFalse(relaunched.connection.resetIncomplete)
        XCTAssertEqual(relaunched.connection.panel, .setup)

        // Simulate crash/interruption when file is ALREADY absent but vela.resetPending is still set,
        // or when Keychain cleanup failed after file deletion.
        h.defaults.set(true, forKey: ConnectionStore.resetKey)
        let lockedSecrets = FailingDeleteSecretStore()
        let lockedRelaunch = h.reinstantiate(secretStore: lockedSecrets, persistence: relaunchPersistence)
        XCTAssertTrue(lockedRelaunch.connection.resetIncomplete)
        lockedRelaunch.resetLocalState()
        XCTAssertTrue(lockedRelaunch.connection.resetIncomplete)
        XCTAssertTrue(h.defaults.bool(forKey: ConnectionStore.resetKey))

        // Retry with unlocked Keychain when file is already absent: succeeds safely!
        let unlockedRetry = h.reinstantiate(secretStore: InMemorySecretStore(), persistence: relaunchPersistence)
        XCTAssertTrue(unlockedRetry.connection.resetIncomplete)
        unlockedRetry.resetLocalState()
        XCTAssertFalse(unlockedRetry.connection.resetIncomplete)
        XCTAssertFalse(h.defaults.bool(forKey: ConnectionStore.resetKey))
        XCTAssertEqual(relaunchPersistence.loadCount, 0)
    }

    // MARK: - 10. Incremental Sync, Change Hints & Exact RPC Counts

    private static func scriptedEnvelope(
        prose: String,
        coverage: String = "complete",
        issues: [String] = [],
        tasks: [[String: Any]]
    ) -> String {
        let payload: [String: Any] = [
            "version": 1,
            "coverage": coverage,
            "issues": issues,
            "tasks": tasks
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let json = String(decoding: data, as: UTF8.self)
        return "\(prose)\n\n```vela-tasks\n\(json)\n```"
    }

    private static func scriptedPrompt(
        routineId: String,
        threadId: String,
        runId: String,
        position: Int,
        seq: Int,
        trigger: String = "scheduled"
    ) -> TaskJSON {
        [
            "itemId": "p-\(runId)-\(position)",
            "position": position,
            "runId": runId,
            "type": "user_message",
            "status": "completed",
            "sourceThreadId": threadId,
            "visibility": "local",
            "messageId": "scheduled-task-message:\(routineId):\(seq):\(trigger)",
            "text": "Run routine"
        ]
    }

    private static func scriptedChatPrompt(
        threadId: String,
        runId: String,
        position: Int,
        text: String
    ) -> TaskJSON {
        [
            "itemId": "c-\(runId)-\(position)",
            "position": position,
            "runId": runId,
            "type": "user_message",
            "status": "completed",
            "sourceThreadId": threadId,
            "visibility": "local",
            "messageId": "chat-msg-\(position)",
            "text": text
        ]
    }

    private static func scriptedAssistant(
        threadId: String,
        runId: String,
        position: Int,
        itemId: String,
        text: String
    ) -> TaskJSON {
        [
            "itemId": itemId,
            "position": position,
            "runId": runId,
            "type": "assistant_message",
            "status": "completed",
            "sourceThreadId": threadId,
            "visibility": "local",
            "text": text
        ]
    }

    private static func scriptedRun(
        _ runId: String,
        ordinal: Int?,
        status: String,
        startedAt: String = "2026-12-20T07:30:00Z",
        completedAt: String = "2026-12-20T07:31:00Z"
    ) -> TaskJSON {
        var row: TaskJSON = [
            "runId": runId,
            "status": status,
            "startedAt": startedAt,
            "completedAt": completedAt
        ]
        if let ordinal { row["ordinal"] = ordinal }
        return row
    }

    private static let forbiddenRefreshWriteTools: Set<String> = [
        "t3_thread_launch",
        "t3_thread_send",
        "t3_thread_send_attachments",
        "run_scheduled_task_now",
        "schedule_task",
        "delete_scheduled_task"
    ]

    private func mailRoutine(_ id: String) -> T3ScheduledRoutine {
        T3ScheduledRoutine(id: id, title: id, prompt: nil, enabled: true,
                           schedule: .init(type: .interval), projectId: "p", boundThreadId: "t-bound")
    }

    private func summary(_ runId: String) -> T3ThreadSummary {
        T3ThreadSummary(id: "t-bound", title: "Mail", status: "completed", projectId: "p",
                        updatedAt: "2026-12-20T07:31:00Z", latestRunId: runId)
    }

    @MainActor
    private func scriptMailHistory(_ h: TestHarness, count: @escaping () -> Int) {
        h.host.scriptedResponder = { tool, _ in
            guard tool == "t3_thread_read" else { return nil }
            var items: [TaskJSON] = []
            var runs: [TaskJSON] = []
            for n in 1...count() {
                let id = "run-\(n)"
                items.append(Self.scriptedPrompt(routineId: "r-email", threadId: "t-bound", runId: id,
                                                 position: n * 2 - 1, seq: n))
                items.append(Self.scriptedAssistant(threadId: "t-bound", runId: id, position: n * 2,
                                                    itemId: "item-\(n)", text: "Report \(n)"))
                runs.append(Self.scriptedRun(id, ordinal: n, status: "completed"))
            }
            return ["result": ["structuredContent": [
                "thread": ["threadId": "t-bound", "projectId": "p"], "items": items, "recentRuns": runs
            ]]]
        }
    }

    @MainActor
    func testSharedThreadDetailCannotMarkAnotherRoutineAsInspected() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        scriptMailHistory(h) { 2 }
        let first = mailRoutine("other")
        let second = mailRoutine("r-email")
        let oldHint = RoutineTaskThreadHint(summary: summary("old"), inspectedAt: .distantPast)
        try await store.commitHistoryResult(history(1), threadHint: oldHint)
        let latest = summary("run-2")
        try await store.ingestRoutineHistory(for: first, threadHint: .init(summary: latest, inspectedAt: Date()))
        h.host.clearCalls()
        await store.syncRoutines([first, second], threadSummaries: [latest], trigger: .silentRefresh)
        XCTAssertEqual(store.cursor(for: second.id, boundThreadId: "t-bound")?.runId, "run-2")
        XCTAssertEqual(h.host.calls, ["t3_thread_read"])
        h.host.clearCalls()
        await store.syncRoutines([first, second], threadSummaries: [latest], trigger: .silentRefresh)
        XCTAssertTrue(h.host.calls.isEmpty)
    }

    @MainActor
    func testNewHintDuringReadFetchesFreshPagesBeforeCommittingHint() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let routine = mailRoutine("r-email")
        let firstSummary = summary("run-1")
        let secondSummary = summary("run-2")
        var count = 1
        scriptMailHistory(h) { count }
        let held = h.host.holdNextResponse(matching: { tool, _ in tool == "t3_thread_read" })
        let first = Task { await store.syncRoutines([routine], threadSummaries: [firstSummary], trigger: .silentRefresh) }
        await fulfillment(of: [held], timeout: 3)
        count = 2
        let second = Task { await store.syncRoutines([routine], threadSummaries: [secondSummary], trigger: .silentRefresh) }
        await Task.yield()
        h.host.release()
        _ = await (first.value, second.value)
        XCTAssertEqual(h.host.calls, ["t3_thread_read", "t3_thread_read"])
        XCTAssertEqual(store.cursor(for: routine.id, boundThreadId: "t-bound")?.runId, "run-2")
        h.host.clearCalls()
        await store.syncRoutines([routine], threadSummaries: [secondSummary], trigger: .silentRefresh)
        XCTAssertTrue(h.host.calls.isEmpty)
    }

    @MainActor
    func testIncompleteAnswerRemainsRetryableAcrossRelaunchWithSameHint() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let routine = mailRoutine("r-email")
        let hint = summary("run-1")
        let previous = T3RoutineHistoryResult(routineId: routine.id, projectId: "p", boundThreadId: "t-bound",
                                              observations: [], nextCursor: nil, latestRunId: nil)
        try await store.commitHistoryResult(previous, threadHint: .init(summary: hint, inspectedAt: .distantPast))
        h.host.replyText = ""
        await store.syncRoutines([routine], threadSummaries: [hint], trigger: .explicitRefresh)
        XCTAssertNotNil(store.lastSyncError)
        let relaunched = h.reinstantiate()
        relaunched.connection.assistantProjectId = "p"
        h.host.replyText = "Now complete."
        h.host.clearCalls()
        await relaunched.routineTasks.syncRoutines([routine], threadSummaries: [hint], trigger: .silentRefresh)
        XCTAssertEqual(h.host.calls, ["t3_thread_read"])
        XCTAssertEqual(relaunched.routineTasks.cursor(for: routine.id, boundThreadId: "t-bound")?.runId, "run-1")
    }

    @MainActor
    func testConsecutiveSuccessesWithoutScheduleTimestampOrIDAndExactIncrementalRPCCounts() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        var threadSummary: TaskJSON = [
            "threadId": "t-mail",
            "title": "Important Email",
            "projectId": "p",
            "status": "completed",
            "updatedAt": "2026-12-20T07:31:00Z",
            "latestRunId": "run-1",
            "settled": true
        ]
        let report1 = Self.scriptedEnvelope(
            prose: "RAW_REPORT_1_NEVER_PERSIST: Alex wants confirmation by Friday.",
            tasks: [[
                "source": "gmail",
                "threadId": "11111111111111d1",
                "key": "11111111111111d2:confirm_booking",
                "title": "Confirm booking with Alex",
                "dueAt": "2026-12-25T17:00:00+02:00",
                "revision": "11111111111111d2",
                "action": "draft_reply"
            ]]
        )
        let report2 = Self.scriptedEnvelope(
            prose: "RAW_REPORT_2_NEVER_PERSIST: Deadline moved to Wednesday.",
            tasks: [[
                "source": "gmail",
                "threadId": "11111111111111d1",
                "key": "11111111111111d2:confirm_booking",
                "title": "Confirm booking with Alex",
                "dueAt": "2026-12-23T17:00:00+02:00",
                "revision": "222222221122",
                "action": "draft_reply"
            ]]
        )

        var items: [TaskJSON] = [
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-1", position: 1, seq: 1),
            Self.scriptedAssistant(threadId: "t-mail", runId: "run-1", position: 2, itemId: "a1", text: report1)
        ]
        var runs: [TaskJSON] = [Self.scriptedRun("run-1", ordinal: 1, status: "completed")]

        // Schedule row intentionally omits BOTH lastRunAt and lastRunId!
        let scheduleRow: TaskJSON = [
            "scheduledTaskId": "r-mail",
            "projectId": "p",
            "title": "Important Email",
            "enabled": true,
            "boundThreadId": "t-mail",
            "lastRunStatus": "succeeded",
            "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
        ]

        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [scheduleRow]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [threadSummary]]]]
            case "t3_thread_read":
                XCTAssertEqual(args["threadId"] as? String, "t-mail")
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-mail", "projectId": "p"],
                    "view": "messages",
                    "items": items,
                    "recentRuns": runs
                ]]]
            default:
                return nil
            }
        }

        // 1. Initial explicit refresh imports Run 1.
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(h.controller.routineTasks.tasks(in: .open).first?.version, 1)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-1", ordinal: 1))
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_read" }.count, 1)

        // 2. Normal 15-second silent refresh with complete unchanged hints adds ZERO task-history reads.
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list"])

        // 3. Second consecutive success: schedule row is STILL identical (no lastRunAt/lastRunId),
        //    only thread-list hint changes -> 1 incremental history read updates task to version 2!
        items.append(contentsOf: [
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-2", position: 3, seq: 2),
            Self.scriptedAssistant(threadId: "t-mail", runId: "run-2", position: 4, itemId: "a2", text: report2)
        ])
        runs.append(Self.scriptedRun("run-2", ordinal: 2, status: "succeeded", startedAt: "2026-12-20T08:30:00Z", completedAt: "2026-12-20T08:31:00Z"))
        threadSummary["latestRunId"] = "run-2"
        threadSummary["updatedAt"] = "2026-12-20T08:31:00Z"

        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list", "t3_thread_read"])
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)
        let updated = try XCTUnwrap(h.controller.routineTasks.tasks(in: .open).first)
        XCTAssertEqual(updated.version, 2)
        XCTAssertTrue(updated.isUpdated)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-2", ordinal: 2))

        // 4. Subsequent 15-second silent refresh with unchanged complete hints adds ZERO reads.
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list"])

        // 5. Refresh never starts turns or schedules, and raw reports are never persisted.
        XCTAssertTrue(Set(h.host.allCalls).isDisjoint(with: Self.forbiddenRefreshWriteTools))
        let persisted = try String(decoding: Data(contentsOf: h.fileURL), as: UTF8.self)
        XCTAssertFalse(persisted.contains("RAW_REPORT_1_NEVER_PERSIST"))
        XCTAssertFalse(persisted.contains("RAW_REPORT_2_NEVER_PERSIST"))
    }

    @MainActor
    func testInterveningChatAndPausedManualChecksImportWithoutCountingChatTurns() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        var threadSummary: TaskJSON = [
            "threadId": "t-paused",
            "title": "Paused Mail",
            "projectId": "p",
            "status": "completed",
            "updatedAt": "2026-12-20T07:31:00Z",
            "latestRunId": "run-1",
            "settled": true
        ]
        let manualReport1 = Self.scriptedEnvelope(
            prose: "Manual run 1.",
            tasks: [[
                "source": "gmail",
                "threadId": "threadA",
                "key": "msgA:reply_now",
                "title": "Manual finding 1",
                "revision": "msgA"
            ]]
        )
        let fakeChatReport = Self.scriptedEnvelope(
            prose: "Ordinary chat trying to look like a report.",
            tasks: [[
                "source": "gmail",
                "threadId": "threadFake",
                "key": "msgFake:spoofed",
                "title": "Chat turn must never become a task",
                "revision": "msgFake"
            ]]
        )
        let manualReport2 = Self.scriptedEnvelope(
            prose: "Manual run 2.",
            tasks: [[
                "source": "gmail",
                "threadId": "threadB",
                "key": "msgB:review_doc",
                "title": "Manual finding 2",
                "revision": "msgB"
            ]]
        )

        var items: [TaskJSON] = [
            Self.scriptedPrompt(routineId: "r-paused", threadId: "t-paused", runId: "run-1", position: 1, seq: 1, trigger: "manual"),
            Self.scriptedAssistant(threadId: "t-paused", runId: "run-1", position: 2, itemId: "a1", text: manualReport1)
        ]
        var runs: [TaskJSON] = [Self.scriptedRun("run-1", ordinal: 1, status: "completed")]

        let pausedSchedule: TaskJSON = [
            "scheduledTaskId": "r-paused",
            "projectId": "p",
            "title": "Paused Mail",
            "enabled": false,
            "boundThreadId": "t-paused",
            "lastRunStatus": "succeeded",
            "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
        ]

        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [pausedSchedule]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [threadSummary]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-paused", "projectId": "p"],
                    "view": "messages",
                    "items": items,
                    "recentRuns": runs
                ]]]
            default:
                return nil
            }
        }

        // First observation imports paused schedule's manual run 1.
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.controller.routineTasks.tasks(in: .open).map(\.title), ["Manual finding 1"])
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-paused", boundThreadId: "t-paused"), T3RoutineHistoryCursor(runId: "run-1", ordinal: 1))

        // Intervening ordinary Chat turn updates thread hint, but never counts as a routine result.
        items.append(contentsOf: [
            Self.scriptedChatPrompt(threadId: "t-paused", runId: "run-chat", position: 3, text: "Draft a reply"),
            Self.scriptedAssistant(threadId: "t-paused", runId: "run-chat", position: 4, itemId: "a-chat", text: fakeChatReport)
        ])
        runs.append(Self.scriptedRun("run-chat", ordinal: 2, status: "completed"))
        threadSummary["latestRunId"] = "run-chat"
        threadSummary["updatedAt"] = "2026-12-20T08:00:00Z"

        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list", "t3_thread_read"])
        XCTAssertEqual(h.controller.routineTasks.tasks(in: .open).map(\.title), ["Manual finding 1"])
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-paused", boundThreadId: "t-paused"), T3RoutineHistoryCursor(runId: "run-1", ordinal: 1))
        XCTAssertEqual(h.controller.routineTasks.threadHint(for: "r-paused", boundThreadId: "t-paused")?.latestRunId, "run-chat")

        // Next 15s silent refresh sees unchanged chat hint -> zero task-history reads.
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list"])

        // Manual run 2 after the Chat turn imports cleanly and advances cursor to ordinal 3.
        items.append(contentsOf: [
            Self.scriptedPrompt(routineId: "r-paused", threadId: "t-paused", runId: "run-2", position: 5, seq: 2, trigger: "manual"),
            Self.scriptedAssistant(threadId: "t-paused", runId: "run-2", position: 6, itemId: "a2", text: manualReport2)
        ])
        runs.append(Self.scriptedRun("run-2", ordinal: 3, status: "completed"))
        threadSummary["latestRunId"] = "run-2"
        threadSummary["updatedAt"] = "2026-12-20T09:00:00Z"

        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list", "t3_thread_read"])
        XCTAssertEqual(Set(h.controller.routineTasks.tasks(in: .open).map(\.title)), ["Manual finding 1", "Manual finding 2"])
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-paused", boundThreadId: "t-paused"), T3RoutineHistoryCursor(runId: "run-2", ordinal: 3))
        XCTAssertTrue(Set(h.host.allCalls).isDisjoint(with: Self.forbiddenRefreshWriteTools))
    }

    @MainActor
    func testMissedRunsFollowedByFailureAndMalformedReportImportOldestFirstWithWarnings() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        var threadSummary: TaskJSON = [
            "threadId": "t-mail",
            "title": "Important Email",
            "projectId": "p",
            "status": "completed",
            "updatedAt": "2026-12-20T07:31:00Z",
            "latestRunId": "run-1",
            "settled": true
        ]
        let report1 = Self.scriptedEnvelope(
            prose: "Initial booking.",
            tasks: [[
                "source": "gmail",
                "threadId": "t1",
                "key": "m1:confirm_booking",
                "title": "Confirm booking",
                "dueAt": "2026-12-25",
                "revision": "m1"
            ]]
        )
        let report2 = Self.scriptedEnvelope(
            prose: "Missed run updated deadline and added invoice.",
            tasks: [
                [
                    "source": "gmail",
                    "threadId": "t1",
                    "key": "m1:confirm_booking",
                    "title": "Confirm booking",
                    "dueAt": "2026-12-23",
                    "revision": "m2"
                ],
                [
                    "source": "gmail",
                    "threadId": "t2",
                    "key": "m3:pay_invoice",
                    "title": "Pay invoice",
                    "revision": "m3"
                ]
            ]
        )
        let malformedReport3 = "Briefing text.\n\n```vela-tasks\n{ broken json\n```"

        var items: [TaskJSON] = [
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-1", position: 1, seq: 1),
            Self.scriptedAssistant(threadId: "t-mail", runId: "run-1", position: 2, itemId: "a1", text: report1)
        ]
        var runs: [TaskJSON] = [Self.scriptedRun("run-1", ordinal: 1, status: "completed")]
        var lastRunStatus = "succeeded"

        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-mail",
                    "projectId": "p",
                    "title": "Important Email",
                    "enabled": true,
                    "boundThreadId": "t-mail",
                    "lastRunStatus": lastRunStatus,
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [threadSummary]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-mail", "projectId": "p"],
                    "view": "messages",
                    "items": items,
                    "recentRuns": runs
                ]]]
            default:
                return nil
            }
        }

        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)

        // Two missed runs (success + malformed) followed by a failed run that obscures the earlier successes.
        items.append(contentsOf: [
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-2", position: 3, seq: 2),
            Self.scriptedAssistant(threadId: "t-mail", runId: "run-2", position: 4, itemId: "a2", text: report2),
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-3", position: 5, seq: 3),
            Self.scriptedAssistant(threadId: "t-mail", runId: "run-3", position: 6, itemId: "a3", text: malformedReport3),
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-4", position: 7, seq: 4)
        ])
        runs.append(contentsOf: [
            Self.scriptedRun("run-2", ordinal: 2, status: "completed"),
            Self.scriptedRun("run-3", ordinal: 3, status: "completed"),
            Self.scriptedRun("run-4", ordinal: 4, status: "failed")
        ])
        lastRunStatus = "failed"
        threadSummary["latestRunId"] = "run-4"
        threadSummary["updatedAt"] = "2026-12-20T10:00:00Z"
        threadSummary["status"] = "failed"

        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)

        // Missed run 2's updates & new task were imported oldest-first; failed run 4 recorded with warning!
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 2)
        let booking = try XCTUnwrap(h.controller.routineTasks.tasks(in: .open).first { $0.title == "Confirm booking" })
        XCTAssertEqual(booking.version, 2)
        XCTAssertTrue(booking.isUpdated)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-4", ordinal: 4))
        let failedOutcome = try XCTUnwrap(h.controller.routineTasks.outcome(for: "r-mail", boundThreadId: "t-mail"))
        XCTAssertEqual(failedOutcome.kind, .failed)
        XCTAssertEqual(failedOutcome.failureDetail, "failed")
        XCTAssertTrue(failedOutcome.hasWarning)

        // Subsequent malformed run 5 is recorded with warning & advances cursor so run 6 still works.
        items.append(contentsOf: [
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-5", position: 8, seq: 5),
            Self.scriptedAssistant(threadId: "t-mail", runId: "run-5", position: 9, itemId: "a5", text: malformedReport3)
        ])
        runs.append(Self.scriptedRun("run-5", ordinal: 5, status: "completed"))
        threadSummary["latestRunId"] = "run-5"
        threadSummary["updatedAt"] = "2026-12-20T11:00:00Z"
        threadSummary["status"] = "completed"

        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 2)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-5", ordinal: 5))
        let malformedOutcome = try XCTUnwrap(h.controller.routineTasks.outcome(for: "r-mail", boundThreadId: "t-mail"))
        XCTAssertEqual(malformedOutcome.kind, .malformedEnvelope)
        XCTAssertEqual(malformedOutcome.failureDetail, "malformed_json")
        XCTAssertTrue(malformedOutcome.hasWarning)

        // Later run 6 after malformed run 5 imports normally.
        let report6 = Self.scriptedEnvelope(
            prose: "Run 6 recovered.",
            tasks: [[
                "source": "gmail",
                "threadId": "t3",
                "key": "m6:send_slides",
                "title": "Send slides",
                "revision": "m6"
            ]]
        )
        items.append(contentsOf: [
            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-6", position: 10, seq: 6),
            Self.scriptedAssistant(threadId: "t-mail", runId: "run-6", position: 11, itemId: "a6", text: report6)
        ])
        runs.append(Self.scriptedRun("run-6", ordinal: 6, status: "completed"))
        threadSummary["latestRunId"] = "run-6"
        threadSummary["updatedAt"] = "2026-12-20T12:00:00Z"

        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 3)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-6", ordinal: 6))
    }

    @MainActor
    func testConcurrentRefreshesDetailReadsTabEntryAndSharedThreadCoalesceAndKeepOrdinaryReports() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        let reportA = Self.scriptedEnvelope(
            prose: "ORDINARY_REPORT_A_NEVER_PERSIST: Booking due Friday.",
            tasks: [[
                "source": "gmail",
                "threadId": "tA",
                "key": "mA:book",
                "title": "Task from routine A",
                "revision": "mA"
            ]]
        )
        let reportB = Self.scriptedEnvelope(
            prose: "ORDINARY_REPORT_B_NEVER_PERSIST: Invoice due Monday.",
            tasks: [[
                "source": "gmail",
                "threadId": "tB",
                "key": "mB:pay",
                "title": "Task from routine B",
                "revision": "mB"
            ]]
        )

        let sharedThread: TaskJSON = [
            "threadId": "t-shared",
            "title": "Shared Routine Log",
            "projectId": "p",
            "status": "completed",
            "updatedAt": "2026-12-20T07:31:00Z",
            "latestRunId": "run-b1",
            "settled": true
        ]
        var scheduleRows: [TaskJSON] = [[
            "scheduledTaskId": "r-a",
            "projectId": "p",
            "title": "Routine A",
            "enabled": true,
            "boundThreadId": "t-shared",
            "lastRunStatus": "succeeded",
            "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
        ]]

        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": scheduleRows]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [sharedThread]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-shared", "projectId": "p"],
                    "view": "messages",
                    "items": [
                        Self.scriptedPrompt(routineId: "r-a", threadId: "t-shared", runId: "run-a1", position: 1, seq: 1),
                        Self.scriptedAssistant(threadId: "t-shared", runId: "run-a1", position: 2, itemId: "aa1", text: reportA),
                        Self.scriptedPrompt(routineId: "r-b", threadId: "t-shared", runId: "run-b1", position: 3, seq: 1),
                        Self.scriptedAssistant(threadId: "t-shared", runId: "run-b1", position: 4, itemId: "ab1", text: reportB)
                    ],
                    "recentRuns": [
                        Self.scriptedRun("run-a1", ordinal: 1, status: "completed"),
                        Self.scriptedRun("run-b1", ordinal: 2, status: "completed")
                    ]
                ]]]
            default:
                return nil
            }
        }

        // Warm inventory so routineRuns has a current routine row, without importing yet.
        await h.controller.routinesStore.refreshRoutines(force: true)
        let routineA = try XCTUnwrap(h.controller.routinesStore.routines.first)
        h.host.clearCalls()

        // Hold t3_thread_read mid-flight during refreshWorkspace(silent: false) and fire concurrent callers!
        let readEntered = h.host.holdNextResponse(matching: { tool, _ in tool == "t3_thread_read" })
        let refresh1 = Task { await h.controller.refreshWorkspace(silent: false) }
        await fulfillment(of: [readEntered], timeout: 3)

        let refresh2 = Task { await h.controller.refreshWorkspace(silent: false) }
        let detailRead = Task { try await h.controller.routinesStore.routineRuns(routineA) }
        let tabEntry = Task { await h.controller.routinesStore.refreshForTabEntry() }
        await Task.yield()

        h.host.release()
        await refresh1.value
        await refresh2.value
        let runs = try await detailRead.value
        await tabEntry.value

        // All concurrent callers coalesced into ONE single t3_thread_read RPC!
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_read" }.count, 1)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(runs.map(\.id), ["run-a1"])
        XCTAssertEqual(runs.first?.report, reportA)

        // Detail read when cursor is ALREADY current still returns prior ordinary reports idempotently!
        h.host.clearCalls()
        let currentRuns = try await h.controller.routinesStore.routineRuns(routineA)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_read" }.count, 1)
        XCTAssertEqual(currentRuns.map(\.id), ["run-a1"])
        let origin = try XCTUnwrap(currentRuns.first)
        XCTAssertEqual(TasksPresentation.report(for: origin.id, in: currentRuns)?.report, reportA)
        XCTAssertNil(TasksPresentation.report(for: "not-in-history", in: currentRuns))
        XCTAssertEqual(currentRuns.first?.report, reportA)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)

        // Add routine B sharing the SAME bound thread -> one shared page fetch imports B and refreshes A!
        scheduleRows.append([
            "scheduledTaskId": "r-b",
            "projectId": "p",
            "title": "Routine B",
            "enabled": true,
            "boundThreadId": "t-shared",
            "lastRunStatus": "succeeded",
            "schedule": ["type": "fixed_time", "timeOfDay": "08:00"]
        ])
        h.host.clearCalls()
        // Tab entry via selectedTab -> .routines triggers check once; shared thread uses 1 t3_thread_read!
        h.controller.selectedTab = .routines
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_read" }.count, 1)
        XCTAssertEqual(Set(h.controller.routineTasks.tasks(in: .open).map(\.title)), ["Task from routine A", "Task from routine B"])

        // Next 15s silent refresh while still on Routines tab adds ZERO task-history reads!
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_read" }.count, 0)

        // No raw report prose persisted on disk.
        let persisted = try String(decoding: Data(contentsOf: h.fileURL), as: UTF8.self)
        XCTAssertFalse(persisted.contains("ORDINARY_REPORT_A_NEVER_PERSIST"))
        XCTAssertFalse(persisted.contains("ORDINARY_REPORT_B_NEVER_PERSIST"))
    }

    @MainActor
    func testOlderThreadsAndIncompleteHintsUseBoundedRotatingFallbackAtTwoMinuteIntervalWithBackoff() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        // r-1, r-2, r-3 are older threads missing from t3_thread_list;
        // r-4 is in t3_thread_list with an incomplete hint (no latestRunId);
        // r-5 is in t3_thread_list with a complete hint.
        let routinesJSON: [TaskJSON] = (1...5).map { idx in
            [
                "scheduledTaskId": "r-\(idx)",
                "projectId": "p",
                "title": "Routine \(idx)",
                "enabled": true,
                "boundThreadId": "t-\(idx)",
                "lastRunStatus": "succeeded",
                "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
            ]
        }
        let threadListJSON: [TaskJSON] = [
            [
                "threadId": "t-4",
                "title": "Routine 4",
                "projectId": "p",
                "status": "completed",
                "updatedAt": "2026-12-20T07:31:00Z",
                "settled": true
                // latestRunId omitted -> incomplete hint!
            ],
            [
                "threadId": "t-5",
                "title": "Routine 5",
                "projectId": "p",
                "status": "completed",
                "updatedAt": "2026-12-20T07:31:00Z",
                "latestRunId": "run-5-1",
                "settled": true
            ]
        ]

        var failThreadIDs = Set<String>()
        var extraRunForT1 = false

        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": routinesJSON]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": threadListJSON]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? ""
                if failThreadIDs.contains(tid) {
                    return ["result": ["isError": true, "content": [["type": "text", "text": "Temporary host error"]]]]
                }
                let idx = String(tid.dropFirst(2))
                let rid = "r-\(idx)"
                let report = Self.scriptedEnvelope(
                    prose: "Report \(idx)",
                    tasks: [[
                        "source": "gmail",
                        "threadId": "g-\(idx)",
                        "key": "m-\(idx):check",
                        "title": "Task \(idx)",
                        "revision": "m-\(idx)"
                    ]]
                )
                var items: [TaskJSON] = [
                    Self.scriptedPrompt(routineId: rid, threadId: tid, runId: "run-\(idx)-1", position: 1, seq: 1),
                    Self.scriptedAssistant(threadId: tid, runId: "run-\(idx)-1", position: 2, itemId: "a-\(idx)-1", text: report)
                ]
                var runs: [TaskJSON] = [Self.scriptedRun("run-\(idx)-1", ordinal: 1, status: "completed")]
                if tid == "t-1" && extraRunForT1 {
                    let report2 = Self.scriptedEnvelope(
                        prose: "Report 1 run 2",
                        tasks: [[
                            "source": "gmail",
                            "threadId": "g-1-new",
                            "key": "m-1-new:followup",
                            "title": "Task 1 after recovery",
                            "revision": "m-1-new"
                        ]]
                    )
                    items.append(contentsOf: [
                        Self.scriptedPrompt(routineId: rid, threadId: tid, runId: "run-1-2", position: 3, seq: 2),
                        Self.scriptedAssistant(threadId: tid, runId: "run-1-2", position: 4, itemId: "a-1-2", text: report2)
                    ])
                    runs.append(Self.scriptedRun("run-1-2", ordinal: 2, status: "completed"))
                }
                return ["result": ["structuredContent": [
                    "thread": ["threadId": tid, "projectId": "p"],
                    "view": "messages",
                    "items": items,
                    "recentRuns": runs
                ]]]
            default:
                return nil
            }
        }

        // t = 0: initial explicit refresh inspects all 5 routines.
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 5)

        // t = 15s: silent refresh does ZERO task-history reads.
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list"])

        // t = 120s (2-minute inventory interval): bounded rotating fallback reads ONLY 2 (t-1, t-2); t-5 untouched!
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(105)
        await h.controller.refreshWorkspace(silent: true)
        let firstFallbackThreads = h.host.recordedCalls
            .filter { $0.tool == "t3_thread_read" }
            .compactMap { $0.args["threadId"] as? String }
        XCTAssertEqual(firstFallbackThreads, ["t-1", "t-2"])

        // t = 135s: between intervals -> ZERO task-history reads.
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list"])

        // t = 240s: rotates to the next 2 eligible routines (t-3 missing, t-4 incomplete hint).
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(105)
        await h.controller.refreshWorkspace(silent: true)
        let secondFallbackThreads = h.host.recordedCalls
            .filter { $0.tool == "t3_thread_read" }
            .compactMap { $0.args["threadId"] as? String }
        XCTAssertEqual(secondFallbackThreads, ["t-3", "t-4"])

        // t = 360s: wraps back to t-1, t-2. Inject failure on t-1 -> backs off 240s (until t = 600s)!
        failThreadIDs.insert("t-1")
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(120)
        await h.controller.refreshWorkspace(silent: true)
        let thirdFallbackThreads = h.host.recordedCalls
            .filter { $0.tool == "t3_thread_read" }
            .compactMap { $0.args["threadId"] as? String }
        XCTAssertEqual(thirdFallbackThreads, ["t-1", "t-2"])
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 5, "Previous verified tasks stay visible after transient error")

        // t = 480s: t-1 is STILL backed off (< 600s); t-3 and t-4 rotate normally.
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(120)
        await h.controller.refreshWorkspace(silent: true)
        let fourthFallbackThreads = h.host.recordedCalls
            .filter { $0.tool == "t3_thread_read" }
            .compactMap { $0.args["threadId"] as? String }
        XCTAssertEqual(fourthFallbackThreads, ["t-3", "t-4"])

        // t = 600s: backoff expired -> t-1 retries, recovers, and imports its new run!
        failThreadIDs.remove("t-1")
        extraRunForT1 = true
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(120)
        await h.controller.refreshWorkspace(silent: true)
        let fifthFallbackThreads = h.host.recordedCalls
            .filter { $0.tool == "t3_thread_read" }
            .compactMap { $0.args["threadId"] as? String }
        XCTAssertEqual(fifthFallbackThreads, ["t-1", "t-2"])
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 6)
        XCTAssertTrue(h.controller.routineTasks.tasks(in: .open).contains { $0.title == "Task 1 after recovery" })
    }

    @MainActor
    func testPaginationFailurePendingMetadataUnfinishedRunAndStorageRetryWithUnchangedHints() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        var threadSummary: TaskJSON = [
            "threadId": "t-mail",
            "title": "Important Email",
            "projectId": "p",
            "status": "completed",
            "updatedAt": "2026-12-20T07:31:00Z",
            "latestRunId": "run-2",
            "settled": true
        ]

        let r1Text = Self.scriptedEnvelope(prose: "Run 1", tasks: [[
            "source": "gmail", "threadId": "g1", "key": "m1:a", "title": "Task 1", "revision": "m1"
        ]])
        let r2Text = Self.scriptedEnvelope(prose: "Run 2", tasks: [[
            "source": "gmail", "threadId": "g2", "key": "m2:b", "title": "Task 2", "revision": "m2"
        ]])
        let r3Text = Self.scriptedEnvelope(prose: "Run 3", tasks: [[
            "source": "gmail", "threadId": "g3", "key": "m3:c", "title": "Task 3", "revision": "m3"
        ]])
        let r4Text = Self.scriptedEnvelope(prose: "Run 4", tasks: [[
            "source": "gmail", "threadId": "g4", "key": "m4:d", "title": "Task 4", "revision": "m4"
        ]])
        let r5Text = Self.scriptedEnvelope(prose: "Run 5", tasks: [[
            "source": "gmail", "threadId": "g5", "key": "m5:e", "title": "Task 5", "revision": "m5"
        ]])

        enum Phase { case pendingRun2, run2Ready, paginatedFailPage2, paginatedFixed, run5StorageRetry }
        var phase: Phase = .pendingRun2

        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-mail",
                    "projectId": "p",
                    "title": "Important Email",
                    "enabled": true,
                    "boundThreadId": "t-mail",
                    "lastRunStatus": "succeeded",
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [threadSummary]]]]
            case "t3_thread_read":
                let beforePosition = args["beforePosition"] as? Int
                switch phase {
                case .pendingRun2:
                    // Run 1 is complete; Run 2 prompt exists but metadata is still pending!
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": "t-mail", "projectId": "p"],
                        "view": "messages",
                        "items": [
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-1", position: 1, seq: 1),
                            Self.scriptedAssistant(threadId: "t-mail", runId: "run-1", position: 2, itemId: "a1", text: r1Text),
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-2", position: 3, seq: 2),
                            Self.scriptedAssistant(threadId: "t-mail", runId: "run-2", position: 4, itemId: "a2", text: r2Text)
                        ],
                        "recentRuns": [Self.scriptedRun("run-1", ordinal: 1, status: "completed")]
                    ]]]
                case .run2Ready:
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": "t-mail", "projectId": "p"],
                        "view": "messages",
                        "items": [
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-1", position: 1, seq: 1),
                            Self.scriptedAssistant(threadId: "t-mail", runId: "run-1", position: 2, itemId: "a1", text: r1Text),
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-2", position: 3, seq: 2),
                            Self.scriptedAssistant(threadId: "t-mail", runId: "run-2", position: 4, itemId: "a2", text: r2Text)
                        ],
                        "recentRuns": [
                            Self.scriptedRun("run-1", ordinal: 1, status: "completed"),
                            Self.scriptedRun("run-2", ordinal: 2, status: "completed")
                        ]
                    ]]]
                case .paginatedFailPage2, .paginatedFixed:
                    let allRuns = [
                        Self.scriptedRun("run-1", ordinal: 1, status: "completed"),
                        Self.scriptedRun("run-2", ordinal: 2, status: "completed"),
                        Self.scriptedRun("run-3", ordinal: 3, status: "completed"),
                        Self.scriptedRun("run-4", ordinal: 4, status: "completed")
                    ]
                    if beforePosition == nil {
                        return ["result": ["structuredContent": [
                            "thread": ["threadId": "t-mail", "projectId": "p"],
                            "view": "messages",
                            "hasMore": false,
                            "earlierPosition": 7,
                            "items": [
                                Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-4", position: 7, seq: 4),
                                Self.scriptedAssistant(threadId: "t-mail", runId: "run-4", position: 8, itemId: "a4", text: r4Text)
                            ],
                            "recentRuns": allRuns
                        ]]]
                    } else {
                        if phase == .paginatedFailPage2 {
                            return ["result": ["isError": true, "content": [["type": "text", "text": "Page 2 timeout"]]]]
                        }
                        return ["result": ["structuredContent": [
                            "thread": ["threadId": "t-mail", "projectId": "p"],
                            "view": "messages",
                            "hasMore": true,
                            "items": [
                                Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-2", position: 3, seq: 2),
                                Self.scriptedAssistant(threadId: "t-mail", runId: "run-2", position: 4, itemId: "a2", text: r2Text),
                                Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-3", position: 5, seq: 3),
                                Self.scriptedAssistant(threadId: "t-mail", runId: "run-3", position: 6, itemId: "a3", text: r3Text)
                            ],
                            "recentRuns": allRuns
                        ]]]
                    }
                case .run5StorageRetry:
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": "t-mail", "projectId": "p"],
                        "view": "messages",
                        "items": [
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-4", position: 7, seq: 4),
                            Self.scriptedAssistant(threadId: "t-mail", runId: "run-4", position: 8, itemId: "a4", text: r4Text),
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-5", position: 9, seq: 5),
                            Self.scriptedAssistant(threadId: "t-mail", runId: "run-5", position: 10, itemId: "a5", text: r5Text)
                        ],
                        "recentRuns": [
                            Self.scriptedRun("run-4", ordinal: 4, status: "completed"),
                            Self.scriptedRun("run-5", ordinal: 5, status: "completed")
                        ]
                    ]]]
                }
            default:
                return nil
            }
        }

        // 1. Pending metadata on run-2: commits run-1 ONLY, stops before run-2, does NOT save threadHint!
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-1", ordinal: 1))
        XCTAssertNil(h.controller.routineTasks.threadHint(for: "r-mail", boundThreadId: "t-mail"))

        // 2. Keep hints UNCHANGED, metadata appears -> silent refresh retries and imports run-2!
        phase = .run2Ready
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 2)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-2", ordinal: 2))
        XCTAssertEqual(h.controller.routineTasks.threadHint(for: "r-mail", boundThreadId: "t-mail")?.latestRunId, "run-2")

        // 3. Pagination failure on page 2: cursor stays at run-2, Tasks 1-2 stay visible!
        phase = .paginatedFailPage2
        threadSummary["latestRunId"] = "run-4"
        threadSummary["updatedAt"] = "2026-12-20T09:00:00Z"
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 2)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-2", ordinal: 2))
        XCTAssertNotNil(h.controller.routineTasks.lastSyncError)

        // 15s later: still in 30s backoff for same failing hint -> 0 t3_thread_read calls.
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.calls, ["t3_thread_list"])

        // 30s after failure (with UNCHANGED hints): retries pagination, imports run-3 then run-4!
        phase = .paginatedFixed
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_read" }.count, 2)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 4)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-4", ordinal: 4))
        XCTAssertNil(h.controller.routineTasks.lastSyncError)

        // 4. Storage write failure on run-5: cursor stays at run-4, tasks 1-4 remain visible,
        //    and next silent refresh retries immediately even with UNCHANGED hints!
        phase = .run5StorageRetry
        threadSummary["latestRunId"] = "run-5"
        threadSummary["updatedAt"] = "2026-12-20T10:00:00Z"
        h.persistence.failNextSave(with: TestStorageError.diskFull)
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertNotNil(h.controller.routineTasks.persistenceError)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 4)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-4", ordinal: 4))

        // Unchanged hints -> retries storage commit and succeeds!
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertNil(h.controller.routineTasks.persistenceError)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 5)
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-5", ordinal: 5))
    }

    @MainActor
    func testHistoryGapPreservesDecisionsExposesGapAndProcessesNewerRuns() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        var threadSummary: TaskJSON = [
            "threadId": "t-mail",
            "title": "Important Email",
            "projectId": "p",
            "status": "completed",
            "updatedAt": "2026-12-20T07:31:00Z",
            "latestRunId": "run-1",
            "settled": true
        ]
        let report1 = Self.scriptedEnvelope(
            prose: "Initial booking.",
            tasks: [[
                "source": "gmail",
                "threadId": "t1",
                "key": "m1:confirm_booking",
                "title": "Confirm booking",
                "dueAt": "2026-12-25",
                "revision": "m1"
            ]]
        )
        let report61 = Self.scriptedEnvelope(
            prose: "Unchanged booking plus new lease.",
            tasks: [
                [
                    "source": "gmail",
                    "threadId": "t1",
                    "key": "m1:confirm_booking",
                    "title": "Confirm booking",
                    "dueAt": "2026-12-25",
                    "revision": "m1"
                ],
                [
                    "source": "gmail",
                    "threadId": "t2",
                    "key": "m61:sign_lease",
                    "title": "Sign lease",
                    "revision": "m61"
                ]
            ]
        )

        var expiredWindow = false
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-mail",
                    "projectId": "p",
                    "title": "Important Email",
                    "enabled": true,
                    "boundThreadId": "t-mail",
                    "lastRunStatus": "succeeded",
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [threadSummary]]]]
            case "t3_thread_read":
                if !expiredWindow {
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": "t-mail", "projectId": "p"],
                        "view": "messages",
                        "items": [
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-1", position: 1, seq: 1),
                            Self.scriptedAssistant(threadId: "t-mail", runId: "run-1", position: 2, itemId: "a1", text: report1)
                        ],
                        "recentRuns": [Self.scriptedRun("run-1", ordinal: 1, status: "completed")]
                    ]]]
                }
                let runLimit = (args["runLimit"] as? Int) ?? 32
                let startOrdinal = 61 - runLimit + 1
                let recent = (startOrdinal...61).map { ord in
                    Self.scriptedRun("run-\(ord)", ordinal: ord, status: "completed")
                }
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-mail", "projectId": "p", "runCount": 61],
                    "view": "messages",
                    "hasMore": false,
                    "items": [
                        Self.scriptedPrompt(routineId: "r-mail", threadId: "t-mail", runId: "run-61", position: 121, seq: 61),
                        Self.scriptedAssistant(threadId: "t-mail", runId: "run-61", position: 122, itemId: "a61", text: report61)
                    ],
                    "recentRuns": recent
                ]]]
            default:
                return nil
            }
        }

        // Import run-1 and settle Confirm booking locally.
        await h.controller.refreshWorkspace(silent: false)
        let booking = try XCTUnwrap(h.controller.routineTasks.tasks(in: .open).first)
        _ = try await h.controller.routineTasks.settle(identity: booking.identity, displayedVersion: booking.version)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 0)

        // Advance beyond the host's 50-run retention window -> run-1 metadata expired!
        expiredWindow = true
        threadSummary["latestRunId"] = "run-61"
        threadSummary["updatedAt"] = "2026-12-21T07:31:00Z"
        h.host.clearCalls()
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)

        // Reader escalated runLimit 32 -> 50, exposed history gap, preserved settled booking, and created Sign lease!
        let runLimits = h.host.recordedCalls
            .filter { $0.tool == "t3_thread_read" }
            .compactMap { $0.args["runLimit"] as? Int }
        XCTAssertEqual(runLimits, [32, 50])

        let gap = try XCTUnwrap(h.controller.routineTasks.historyGap(for: "r-mail", boundThreadId: "t-mail"))
        XCTAssertEqual(gap.missingCursor, T3RoutineHistoryCursor(runId: "run-1", ordinal: 1))
        XCTAssertEqual(gap.earliestAvailableRunId, "run-12")
        XCTAssertEqual(gap.earliestAvailableOrdinal, 12)
        XCTAssertEqual(h.controller.routineTasks.task(for: booking.identity)?.triageState, .settled)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(h.controller.routineTasks.tasks(in: .open).map(\.title), ["Sign lease"])
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-mail"), T3RoutineHistoryCursor(runId: "run-61", ordinal: 61))

        // Gap and decisions survive relaunch.
        let reloaded = h.reinstantiate()
        reloaded.connection.assistantProjectId = "p"
        XCTAssertNotNil(reloaded.routineTasks.historyGap(for: "r-mail", boundThreadId: "t-mail"))
        XCTAssertEqual(reloaded.routineTasks.task(for: booking.identity)?.triageState, .settled)
        XCTAssertEqual(reloaded.routineTasks.tasks(in: .open).map(\.title), ["Sign lease"])
    }

    @MainActor
    func testRebindingDiscardsLateOldBindingStartsFreshWindowAndTransientErrorsKeepTasksVisible() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        var currentTime = Date(timeIntervalSince1970: 1_797_750_000)
        h.controller.now = { currentTime }

        var activeBoundThread = "t-old"
        var failWorkspace = false

        let oldRun1 = Self.scriptedEnvelope(prose: "Old 1", tasks: [[
            "source": "gmail", "threadId": "g-old-1", "key": "m-old-1:a", "title": "Settled old task", "revision": "m-old-1"
        ]])
        let staleOldRun2 = Self.scriptedEnvelope(prose: "Stale old 2", tasks: [[
            "source": "gmail", "threadId": "g-stale", "key": "m-stale:x", "title": "Stale late finding", "revision": "m-stale"
        ]])
        let newRun1 = Self.scriptedEnvelope(prose: "New 1", tasks: [[
            "source": "gmail", "threadId": "g-new-1", "key": "m-new-1:b", "title": "Fresh bound task", "revision": "m-new-1"
        ]])
        var includeOldRun2 = false

        h.host.scriptedResponder = { tool, args in
            if failWorkspace {
                return ["result": ["isError": true, "content": [["type": "text", "text": "Transient offline error"]]]]
            }
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "orchestrator_capabilities":
                return ["result": ["structuredContent": ["providers": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-mail",
                    "projectId": "p",
                    "title": "Important Email",
                    "enabled": true,
                    "boundThreadId": activeBoundThread,
                    "lastRunStatus": "succeeded",
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [[
                    "threadId": activeBoundThread,
                    "title": "Important Email",
                    "projectId": "p",
                    "status": "completed",
                    "updatedAt": activeBoundThread == "t-old" ? "2026-12-20T07:31:00Z" : "2026-12-21T07:31:00Z",
                    "latestRunId": activeBoundThread == "t-old" ? "old-1" : "new-1",
                    "settled": true
                ]]]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? ""
                if tid == "t-old" {
                    var items = [
                        Self.scriptedPrompt(routineId: "r-mail", threadId: "t-old", runId: "old-1", position: 1, seq: 1),
                        Self.scriptedAssistant(threadId: "t-old", runId: "old-1", position: 2, itemId: "ao1", text: oldRun1)
                    ]
                    var runs = [Self.scriptedRun("old-1", ordinal: 1, status: "completed")]
                    if includeOldRun2 {
                        items.append(contentsOf: [
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-old", runId: "old-2", position: 3, seq: 2),
                            Self.scriptedAssistant(threadId: "t-old", runId: "old-2", position: 4, itemId: "ao2", text: staleOldRun2)
                        ])
                        runs.append(Self.scriptedRun("old-2", ordinal: 2, status: "completed"))
                    }
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": "t-old", "projectId": "p"],
                        "view": "messages",
                        "items": items,
                        "recentRuns": runs
                    ]]]
                } else {
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": "t-new", "projectId": "p"],
                        "view": "messages",
                        "items": [
                            Self.scriptedPrompt(routineId: "r-mail", threadId: "t-new", runId: "new-1", position: 1, seq: 1),
                            Self.scriptedAssistant(threadId: "t-new", runId: "new-1", position: 2, itemId: "an1", text: newRun1)
                        ],
                        "recentRuns": [Self.scriptedRun("new-1", ordinal: 1, status: "completed")]
                    ]]]
                }
            default:
                return nil
            }
        }

        // 1. Initial sync on t-old; user settles old task.
        await h.controller.refreshWorkspace(silent: false)
        let oldTask = try XCTUnwrap(h.controller.routineTasks.tasks(in: .open).first)
        _ = try await h.controller.routineTasks.settle(identity: oldTask.identity, displayedVersion: oldTask.version)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 0)

        // 2. Start a read for t-old and hold it mid-flight.
        includeOldRun2 = true
        let oldRoutine = try XCTUnwrap(h.controller.routinesStore.routines.first)
        let heldOldRead = h.host.holdNextResponse(matching: { tool, args in
            tool == "t3_thread_read" && args["threadId"] as? String == "t-old"
        })
        let lateOldTask = Task { try await h.controller.routineTasks.ingestRoutineHistory(for: oldRoutine) }
        await fulfillment(of: [heldOldRead], timeout: 3)

        // 3. Rebind routine to t-new and refresh workspace -> applies rebindRoutine and imports t-new!
        activeBoundThread = "t-new"
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.controller.routineTasks.activeReducerState?.routineStates["r-mail"]?.activeBoundThreadId, "t-new")
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-new"), T3RoutineHistoryCursor(runId: "new-1", ordinal: 1))
        XCTAssertEqual(h.controller.routineTasks.tasks(in: .open).map(\.title), ["Fresh bound task"])
        XCTAssertEqual(h.controller.routineTasks.task(for: oldTask.identity)?.triageState, .settled)

        // 4. Release held late read for t-old -> must be discarded!
        h.host.release()
        do {
            _ = try await lateOldTask.value
            XCTFail("Expected staleContext rejection for retired binding")
        } catch let error as RoutineTaskStoreError {
            XCTAssertEqual(error, .staleContext)
        }
        XCTAssertEqual(h.controller.routineTasks.tasks(in: .open).map(\.title), ["Fresh bound task"])
        XCTAssertEqual(h.controller.routineTasks.cursor(for: "r-mail", boundThreadId: "t-old"), T3RoutineHistoryCursor(runId: "old-1", ordinal: 1))

        // 5. Transient refresh failure in the same authorized scope keeps previous verified tasks visible.
        failWorkspace = true
        currentTime = currentTime.addingTimeInterval(15)
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertNotNil(h.controller.chat.workspaceError)
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(h.controller.routineTasks.tasks(in: .open).map(\.title), ["Fresh bound task"])
        XCTAssertEqual(h.controller.routineTasks.task(for: oldTask.identity)?.triageState, .settled)
    }

    // MARK: - Scoped Task Composer, Frozen Launch & Delivery Recovery

    @MainActor
    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(3)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func seedTwoOpenTasks(in harness: TestHarness) async throws -> (RoutineTaskRecord, RoutineTaskRecord) {
        let findingA = try makeFinding(
            index: 0,
            threadId: "11111111111111a1",
            keyRaw: "11111111111111a2:confirm_booking",
            title: "Confirm booking with Alex",
            summary: "Deadline is Friday at 17:00.",
            dueAtRaw: "2026-12-25T17:00:00+02:00",
            revision: "11111111111111a2",
            sourceURL: "https://mail.google.com/mail/u/0/#inbox/11111111111111a1",
            action: .draftReply
        )
        let findingB = try makeFinding(
            index: 1,
            threadId: "11111111111111b1",
            keyRaw: "11111111111111b2:review_contract",
            title: "Review rental contract",
            summary: "Check clause 4.",
            dueAtRaw: "2026-12-26",
            revision: "11111111111111b2",
            sourceURL: "https://mail.google.com/mail/u/0/#inbox/11111111111111b1",
            action: .review
        )
        let obs = makeObservation(runId: "run-1", ordinal: 1, promptPosition: 1, findings: [findingA, findingB])
        let result = T3RoutineHistoryResult(
            routineId: obs.routineId,
            projectId: obs.projectId,
            boundThreadId: obs.boundThreadId,
            observations: [obs],
            nextCursor: obs.cursor,
            latestRunId: obs.runId
        )
        try await harness.controller.routineTasks.commitHistoryResult(result)
        let open = harness.controller.routineTasks.tasks(in: .open)
        let taskA = try XCTUnwrap(open.first { $0.title == "Confirm booking with Alex" })
        let taskB = try XCTUnwrap(open.first { $0.title == "Review rental contract" })
        return (taskA, taskB)
    }

    @MainActor
    private func installStandardCapabilities(on controller: VoiceSessionController) {
        controller.connection.providerCapabilities = [
            T3ProviderCapability(
                providerInstanceId: "prov-1",
                driverKind: "example",
                displayName: "Example",
                models: [
                    T3ModelCapability(id: "model-a", label: "Model A", effortOption: T3EffortOption(optionId: "effort", values: ["low", "high"], defaultValue: "high")),
                    T3ModelCapability(id: "model-b", label: "Model B")
                ]
            )
        ]
    }

    @MainActor
    func testIndependentTaskTodayAndNewThreadDraftsUntouchedSeedingVoiceGuardAndReuseExistingLink() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)
        installStandardCapabilities(on: h.controller)
        let chat = h.controller.chat

        // Stage Today and New Thread drafts independently.
        let todayRoute = try XCTUnwrap(chat.todayRoute)
        let newRoute = ChatRoute(serverID: h.server.id, destination: .new)
        let modelA = T3ModelSelection(provider: "example", instanceId: "prov-1", model: "model-a", effortOptionId: "effort", effortValue: "high")
        let modelB = T3ModelSelection(provider: "example", instanceId: "prov-1", model: "model-b")
        let fileToday = try T3Attachment(name: "today.txt", mimeType: "text/plain", data: Data("today".utf8))
        let fileNew = try T3Attachment(name: "new.txt", mimeType: "text/plain", data: Data("new".utf8))
        let fileA = try T3Attachment(name: "booking.pdf", mimeType: "application/pdf", data: Data("pdf-a".utf8))
        let fileB = try T3Attachment(name: "contract.pdf", mimeType: "application/pdf", data: Data("pdf-b".utf8))

        chat.drafts[todayRoute] = "Today note"
        chat.draftAttachments[todayRoute] = [fileToday]
        chat.setModelSelection(modelA, for: todayRoute)

        chat.drafts[newRoute] = "New thread draft"
        chat.draftAttachments[newRoute] = [fileNew]
        chat.setModelSelection(modelB, for: newRoute)

        // Open task A (English) -> seeded once on untouched route with validated source identifiers only.
        let routeA = try XCTUnwrap(chat.openRoutineTask(taskA))
        XCTAssertEqual(routeA.destination, .routineTask(taskA.id))
        XCTAssertEqual(chat.chatRoute, routeA)
        XCTAssertEqual(chat.drafts[routeA], taskA.draftPrompt(language: .englishUS))
        XCTAssertEqual(h.controller.routineTasks.task(for: taskA.identity)?.draftVersion, 1)

        // Customize task A draft, attachments, and model.
        chat.drafts[routeA] = "Custom draft for Alex"
        chat.draftAttachments[routeA] = [fileA]
        chat.setModelSelection(modelA, for: routeA)

        // Switch language to Estonian and open untouched task B -> localized Estonian template.
        h.controller.connection.settings.language = .estonian
        let routeB = try XCTUnwrap(chat.openRoutineTask(taskB))
        XCTAssertEqual(routeB.destination, .routineTask(taskB.id))
        XCTAssertEqual(chat.drafts[routeB], taskB.draftPrompt(language: .estonian))
        chat.draftAttachments[routeB] = [fileB]
        chat.setModelSelection(modelB, for: routeB)

        // Re-opening task A does NOT overwrite user's edited draft, attachments, or model.
        _ = chat.openRoutineTask(taskA)
        XCTAssertEqual(chat.drafts[routeA], "Custom draft for Alex")
        XCTAssertEqual(chat.draftAttachments[routeA]?.map(\.id), [fileA.id])
        XCTAssertEqual(chat.modelSelection(for: routeA), modelA)

        // Verify Today, New Thread, and Task B remained completely independent.
        XCTAssertEqual(chat.drafts[todayRoute], "Today note")
        XCTAssertEqual(chat.draftAttachments[todayRoute]?.map(\.id), [fileToday.id])
        XCTAssertEqual(chat.modelSelection(for: todayRoute), modelA)
        XCTAssertEqual(chat.drafts[newRoute], "New thread draft")
        XCTAssertEqual(chat.draftAttachments[newRoute]?.map(\.id), [fileNew.id])
        XCTAssertEqual(chat.modelSelection(for: newRoute), modelB)
        XCTAssertEqual(chat.draftAttachments[routeB]?.map(\.id), [fileB.id])
        XCTAssertEqual(chat.modelSelection(for: routeB), modelB)

        // Clearing text does NOT re-seed on revisit and does NOT launch a task thread.
        chat.drafts[routeA] = ""
        chat.draftAttachments[routeA] = nil
        _ = chat.openRoutineTask(taskA)
        XCTAssertEqual(chat.drafts[routeA], "")
        chat.submit("", to: routeA)
        XCTAssertTrue(h.host.calls.isEmpty)

        // Starting Voice Mode or calling routeVoice / dispatch with .routineTask must NEVER launch a task thread.
        h.controller.voice.openVoiceMode(destination: routeA.destination)
        h.controller.voice.closeVoiceMode()
        do {
            _ = try await chat.dispatch("Hello", destination: routeA.destination, instance: h.server, model: nil)
            XCTFail("Expected dispatch to reject routineTask destination")
        } catch T3MCPError.invalidResponse {}
        XCTAssertFalse(h.host.calls.contains("t3_thread_launch"))

        // Re-opening an already-linked task reuses its existing thread link instead of staging another launch.
        _ = try await h.controller.routineTasks.recordPendingLaunch(
            identity: taskB.identity, submittedVersion: 1, clientRequestId: "prelinked-req"
        )
        _ = try await h.controller.routineTasks.confirmThreadLaunch(
            identity: taskB.identity, threadId: "t-existing", submittedVersion: 1, clientRequestId: "prelinked-req"
        )
        let linkedRoute = try XCTUnwrap(chat.openRoutineTask(taskB))
        XCTAssertEqual(linkedRoute.destination, .thread("t-existing"))
        XCTAssertEqual(chat.chatRoute, linkedRoute)
        XCTAssertFalse(h.host.calls.contains("t3_thread_send"))
    }

    @MainActor
    func testStaleDraftRequiresKeepOrResetPreservesAttachmentsAndModelAndNewerVersionStaysOpen() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)
        installStandardCapabilities(on: h.controller)
        let chat = h.controller.chat

        let routeA = try XCTUnwrap(chat.openRoutineTask(taskA))
        let routeB = try XCTUnwrap(chat.openRoutineTask(taskB))
        let fileA = try T3Attachment(name: "a.txt", mimeType: "text/plain", data: Data("a".utf8))
        let fileB = try T3Attachment(name: "b.txt", mimeType: "text/plain", data: Data("b".utf8))
        let modelA = T3ModelSelection(provider: "example", instanceId: "prov-1", model: "model-a", effortOptionId: "effort", effortValue: "high")
        let modelB = T3ModelSelection(provider: "example", instanceId: "prov-1", model: "model-b")

        chat.drafts[routeA] = "My edited booking reply"
        chat.draftAttachments[routeA] = [fileA]
        chat.setModelSelection(modelA, for: routeA)

        chat.drafts[routeB] = "My edited contract review"
        chat.draftAttachments[routeB] = [fileB]
        chat.setModelSelection(modelB, for: routeB)

        // Run 2 moves both deadlines -> both tasks advance to version 2.
        let updatedA = try makeFinding(
            index: 0,
            threadId: "11111111111111a1",
            keyRaw: "11111111111111a2:confirm_booking",
            title: "Confirm booking with Alex",
            summary: "Deadline moved to Wednesday at 17:00.",
            dueAtRaw: "2026-12-23T17:00:00+02:00",
            revision: "222222221122",
            action: .draftReply
        )
        let updatedB = try makeFinding(
            index: 1,
            threadId: "11111111111111b1",
            keyRaw: "11111111111111b2:review_contract",
            title: "Review rental contract",
            summary: "Updated clause 4.",
            dueAtRaw: "2026-12-24",
            revision: "222222221133",
            action: .review
        )
        let obs2 = makeObservation(runId: "run-2", ordinal: 2, promptPosition: 3, findings: [updatedA, updatedB])
        try await h.controller.routineTasks.commitHistoryResult(T3RoutineHistoryResult(
            routineId: obs2.routineId, projectId: obs2.projectId, boundThreadId: obs2.boundThreadId,
            observations: [obs2], nextCursor: obs2.cursor, latestRunId: obs2.runId
        ))

        XCTAssertTrue(chat.isRoutineTaskDraftStale(for: routeA))
        XCTAssertTrue(chat.isRoutineTaskDraftStale(for: routeB))

        // Sending while stale must be blocked before upload or launch.
        chat.submit("My edited booking reply", to: routeA)
        XCTAssertNil(chat.pending[routeA])
        XCTAssertNotNil(chat.routineTaskErrors[routeA])
        XCTAssertTrue(h.host.calls.isEmpty)

        // Reset Prompt on task B replaces text only, preserving attachments and model selection.
        chat.resetRoutineTaskPrompt(for: routeB)
        XCTAssertFalse(chat.isRoutineTaskDraftStale(for: routeB))
        XCTAssertEqual(chat.drafts[routeB], taskB.draftPrompt(language: .englishUS))
        XCTAssertEqual(chat.draftAttachments[routeB]?.map(\.id), [fileB.id])
        XCTAssertEqual(chat.modelSelection(for: routeB), modelB)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskB.identity)?.draftVersion, 2)

        // Keep My Draft on task A preserves custom text, attachments, and model selection.
        chat.keepRoutineTaskDraft(for: routeA)
        XCTAssertFalse(chat.isRoutineTaskDraftStale(for: routeA))
        XCTAssertEqual(chat.drafts[routeA], "My edited booking reply")
        XCTAssertEqual(chat.draftAttachments[routeA]?.map(\.id), [fileA.id])
        XCTAssertEqual(chat.modelSelection(for: routeA), modelA)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskA.identity)?.draftVersion, 2)

        // Submit task A at v2, hold launch, then advance task A to v3 while launch is in flight.
        // Confirmation must save the link with submittedVersion 2 and keep v3 Open (not In Thread).
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_attachment_prepare_upload":
                return ["result": ["structuredContent": ["attachmentId": "att-1", "relativeUrl": "/api/attachments/upload/att-1"]]]
            case "t3_thread_launch":
                return ["result": ["structuredContent": ["threadId": "t-v2", "projectId": "p", "status": "starting", "runId": "r-1"]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        let heldLaunch = h.host.holdNextResponse(matching: { tool, _ in tool == "t3_thread_launch" })
        chat.submit("My edited booking reply", to: routeA)
        await fulfillment(of: [heldLaunch], timeout: 3)

        // v3 arrives while launch for v2 is in flight.
        let v3Finding = try makeFinding(
            index: 0,
            threadId: "11111111111111a1",
            keyRaw: "11111111111111a2:confirm_booking",
            title: "Confirm booking with Alex",
            summary: "Moved again to Tuesday.",
            dueAtRaw: "2026-12-22T17:00:00+02:00",
            revision: "222222229999",
            action: .draftReply
        )
        let obs3 = makeObservation(runId: "run-3", ordinal: 3, promptPosition: 5, findings: [v3Finding])
        try await h.controller.routineTasks.commitHistoryResult(T3RoutineHistoryResult(
            routineId: obs3.routineId, projectId: obs3.projectId, boundThreadId: obs3.boundThreadId,
            observations: [obs3], nextCursor: obs3.cursor, latestRunId: obs3.runId
        ))

        h.host.release()
        try await waitUntil { chat.pending[routeA] == nil && h.controller.routineTasks.task(for: taskA.identity)?.linkedThreadId == "t-v2" }

        let savedTaskA = try XCTUnwrap(h.controller.routineTasks.task(for: taskA.identity))
        XCTAssertEqual(savedTaskA.version, 3)
        XCTAssertEqual(savedTaskA.linkedThreadId, "t-v2")
        XCTAssertNil(savedTaskA.handledVersion)
        XCTAssertEqual(savedTaskA.section, .open)
        XCTAssertNil(h.controller.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertNil(chat.drafts[routeA])
        XCTAssertNil(chat.draftAttachments[routeA])
        // Task B draft must remain completely untouched.
        XCTAssertEqual(chat.draftAttachments[routeB]?.map(\.id), [fileB.id])
    }

    @MainActor
    func testAttachmentsTimeoutAndRetryPreserveFrozenRequestIdUploadsModelAndRuntimeMode() async throws {
        let h = try makeHarness()
        let (taskA, _) = try await seedTwoOpenTasks(in: h)
        installStandardCapabilities(on: h.controller)
        let chat = h.controller.chat

        // Configure explicit runtime mode and model on the task route.
        var updatedServer = h.server
        updatedServer.defaultRuntimeMode = .autoAcceptEdits
        h.controller.connection.instances = [updatedServer]
        h.controller.connection.activeInstanceId = updatedServer.id

        let routeA = try XCTUnwrap(chat.openRoutineTask(taskA))
        let file = try T3Attachment(name: "details.pdf", mimeType: "application/pdf", data: Data([1, 2, 3, 4]))
        let modelA = T3ModelSelection(provider: "example", instanceId: "prov-1", model: "model-a", effortOptionId: "effort", effortValue: "high")
        chat.drafts[routeA] = "Draft reply with attachment"
        chat.draftAttachments[routeA] = [file]
        chat.setModelSelection(modelA, for: routeA)

        var launchAttempts = 0
        var uploadPrepareCount = 0
        h.host.scriptedError = { tool, _ in
            if tool == "t3_thread_launch" && launchAttempts == 0 {
                launchAttempts += 1
                return URLError(.timedOut)
            }
            return nil
        }
        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_attachment_prepare_upload":
                uploadPrepareCount += 1
                return ["result": ["structuredContent": ["attachmentId": "att-frozen-\(uploadPrepareCount)", "relativeUrl": "/api/attachments/upload/att-frozen-\(uploadPrepareCount)"]]]
            case "t3_thread_launch":
                launchAttempts += 1
                return ["result": ["structuredContent": ["threadId": "t-retried", "projectId": "p", "status": "starting", "runId": "run-r1"]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        chat.submit("Draft reply with attachment", to: routeA)
        try await waitUntil { chat.pending[routeA]?.error != nil }

        let firstPending = try XCTUnwrap(chat.pending[routeA])
        XCTAssertTrue(firstPending.uncertain)
        XCTAssertEqual(firstPending.uploads.count, 1)
        let persistedReceipt = try XCTUnwrap(h.controller.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertEqual(persistedReceipt.clientRequestId, firstPending.id.uuidString)
        XCTAssertEqual(persistedReceipt.submittedVersion, 1)
        // Draft must not be cleared while unconfirmed.
        XCTAssertEqual(chat.drafts[routeA], "Draft reply with attachment")
        // Editing without explicit abandonment must be blocked.
        chat.resolveUnsent(routeA, edit: true)
        XCTAssertEqual(chat.pending[routeA]?.id, firstPending.id)

        // Mutate server default runtime mode before retrying to verify retry uses the frozen request.
        var mutatedServer = updatedServer
        mutatedServer.defaultRuntimeMode = .fullAccess
        h.controller.connection.instances = [mutatedServer]

        // Retry in memory -> reuses exact same clientRequestId, upload ID, model, runtime mode, and title.
        chat.retry(routeA)
        try await waitUntil { chat.pending[routeA] == nil && h.controller.routineTasks.task(for: taskA.identity)?.linkedThreadId == "t-retried" }

        XCTAssertEqual(uploadPrepareCount, 1)
        XCTAssertEqual(h.host.uploadPosts.count, 1)
        let launchCalls = h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }
        XCTAssertEqual(launchCalls.count, 2)
        for call in launchCalls {
            XCTAssertEqual(call.args["clientRequestId"] as? String, firstPending.id.uuidString)
            XCTAssertEqual(call.args["generateTitle"] as? Bool, false)
            XCTAssertEqual(call.args["title"] as? String, taskA.title)
            XCTAssertEqual(call.args["runtimeMode"] as? String, T3RuntimeMode.autoAcceptEdits.rawValue)
            XCTAssertEqual((call.args["modelSelection"] as? [String: Any])?["model"] as? String, "model-a")
            let att = (call.args["attachments"] as? [[String: Any]])?.first
            XCTAssertEqual(att?["id"] as? String, "att-frozen-1")
        }
        XCTAssertEqual(chat.chatRoute?.destination, .thread("t-retried"))
        XCTAssertNil(h.controller.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertNil(chat.drafts[routeA])
    }

    @MainActor
    func testUnverifiedLaunchReadAndSettledTaskCannotTriggerAnotherLaunch() async throws {
        let h = try makeHarness()
        let (task, _) = try await seedTwoOpenTasks(in: h)
        let chat = h.controller.chat
        let route = try XCTUnwrap(chat.openRoutineTask(task))
        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_thread_launch":
                return ["result": ["structuredContent": ["threadId": "t-partial"]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": ["thread": ["projectId": "p"]]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        chat.submit("Review", to: route)
        try await waitUntil { chat.pending[route]?.error != nil }
        XCTAssertNil(h.controller.routineTasks.task(for: task.identity)?.linkedThreadId)
        XCTAssertNotNil(h.controller.routineTasks.pendingLaunch(for: task.identity))
        try await h.controller.routineTasks.settle(identity: task.identity, displayedVersion: task.version)
        chat.retry(route)
        try await waitUntil { chat.pending[route]?.error != nil }
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)
        XCTAssertEqual(chat.drafts[route], "Review")
    }

    @MainActor
    func testDoubleTapAndSwitchingRoutesPreventDuplicateLaunchAndPreserveActiveRoute() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)
        let chat = h.controller.chat

        let routeA = try XCTUnwrap(chat.openRoutineTask(taskA))
        let routeB = ChatRoute(serverID: h.server.id, destination: .routineTask(taskB.id))

        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_thread_launch":
                return ["result": ["structuredContent": ["threadId": "t-once", "projectId": "p", "status": "starting"]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        let heldLaunch = h.host.holdNextResponse(matching: { tool, _ in tool == "t3_thread_launch" })
        chat.submit("First tap", to: routeA)
        chat.submit("Second tap", to: routeA)
        await fulfillment(of: [heldLaunch], timeout: 3)

        // Overlapping recovery actions cannot remove or replace an in-flight receipt.
        await chat.checkPendingTaskLaunch(for: routeA)
        await chat.abandonPendingTaskLaunch(for: routeA, editAfterAbandon: true)
        XCTAssertNotNil(h.controller.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertFalse(h.host.recordedCalls.contains { $0.tool == "t3_thread_list" })

        // User switches away to task B before launch finishes.
        _ = chat.openRoutineTask(taskB)
        XCTAssertEqual(chat.chatRoute, routeB)

        h.host.release()
        try await waitUntil { chat.pending[routeA] == nil && h.controller.routineTasks.task(for: taskA.identity)?.linkedThreadId == "t-once" }

        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)
        // Must NOT hijack navigation away from routeB.
        XCTAssertEqual(chat.chatRoute, routeB)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskA.identity)?.section, .inThread)
        XCTAssertNil(chat.drafts[routeA])
    }

    @MainActor
    func testMissingWorkspaceNeverUsesScratchAndPersistenceFailurePreventsLaunch() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)
        let chat = h.controller.chat

        // 1. Missing verified workspace -> rejected before upload or launch, never scratch.
        let routeA = try XCTUnwrap(chat.openRoutineTask(taskA))
        let file = try T3Attachment(name: "note.txt", mimeType: "text/plain", data: Data("hi".utf8))
        chat.draftAttachments[routeA] = [file]
        h.controller.connection.assistantProjectId = nil
        chat.submit("Try without workspace", to: routeA)
        XCTAssertNil(chat.pending[routeA])
        XCTAssertNotNil(chat.routineTaskErrors[routeA])
        XCTAssertEqual(chat.drafts[routeA], "Try without workspace")
        XCTAssertEqual(chat.draftAttachments[routeA]?.map(\.id), [file.id])
        XCTAssertTrue(h.host.calls.isEmpty)

        // 2. Restore workspace, but simulate persistence failure when recording pending receipt before launch.
        h.controller.connection.assistantProjectId = "p"
        let routeB = try XCTUnwrap(chat.openRoutineTask(taskB))
        chat.draftAttachments[routeB] = [file]
        var discardedIDs: [String] = []
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_attachment_prepare_upload":
                return ["result": ["structuredContent": ["attachmentId": "att-lost", "relativeUrl": "/api/attachments/upload/att-lost"]]]
            case "t3_attachment_discard":
                if let id = args["attachmentId"] as? String { discardedIDs.append(id) }
                return ["result": ["structuredContent": [:]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        h.persistence.failNextSave(with: TestStorageError.diskFull)
        chat.submit("Should stop on persistence error", to: routeB)
        try await waitUntil { chat.pending[routeB] == nil && chat.routineTaskErrors[routeB] != nil }

        // Persistence failure must prevent t3_thread_launch completely, discard uploaded file, and keep draft intact.
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 0)
        XCTAssertEqual(discardedIDs, ["att-lost"])
        XCTAssertEqual(chat.drafts[routeB], "Should stop on persistence error")
        XCTAssertEqual(chat.draftAttachments[routeB]?.map(\.id), [file.id])
        XCTAssertNil(h.controller.routineTasks.pendingLaunch(for: taskB.identity))

        // 3. Wrong project returned by t3_thread_launch is rejected and never linked.
        h.host.clearCalls()
        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_attachment_prepare_upload":
                return ["result": ["structuredContent": ["attachmentId": "att-2", "relativeUrl": "/api/attachments/upload/att-2"]]]
            case "t3_thread_launch":
                return ["result": ["structuredContent": ["threadId": "t-wrong", "projectId": "other-workspace", "status": "starting"]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        chat.submit("Launch returning wrong workspace", to: routeB)
        try await waitUntil { chat.pending[routeB]?.error != nil }
        XCTAssertNil(h.controller.routineTasks.task(for: taskB.identity)?.linkedThreadId)
        XCTAssertNotNil(h.controller.routineTasks.pendingLaunch(for: taskB.identity))
    }

    @MainActor
    func testCrashAfterAcceptanceAmbiguousLookupMissRecoveryWithExactlyOneLaunchAndExplicitAbandonment() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)
        let chat = h.controller.chat

        let routeA = try XCTUnwrap(chat.openRoutineTask(taskA))
        var capturedRequestID: String?
        var listMode = "miss"

        h.host.scriptedError = { tool, args in
            if tool == "t3_thread_launch" {
                capturedRequestID = args["clientRequestId"] as? String
                return URLError(.timedOut)
            }
            return nil
        }
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_thread_list":
                guard let reqId = args["clientRequestId"] as? String else {
                    return ["result": ["structuredContent": ["threads": []]]]
                }
                switch listMode {
                case "miss":
                    return ["result": ["structuredContent": ["threads": []]]]
                case "ambiguous":
                    return ["result": ["structuredContent": ["threads": [
                        ["threadId": "t-cand-1", "projectId": "p", "title": taskA.title, "status": "running"],
                        ["threadId": "t-cand-2", "projectId": "p", "title": taskA.title, "status": "running"]
                    ]]]]
                case "wrong_project":
                    return ["result": ["structuredContent": ["threads": [
                        ["threadId": "t-foreign", "projectId": "other", "title": taskA.title, "status": "running", "clientRequestId": reqId]
                    ]]]]
                case "matched":
                    return ["result": ["structuredContent": ["threads": [
                        ["threadId": "t-accepted", "projectId": "p", "title": taskA.title, "status": "running", "clientRequestId": reqId, "settled": false]
                    ]]]]
                default:
                    return ["result": ["structuredContent": ["threads": []]]]
                }
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // Launch times out after host silently accepted it (1 launch sent, receipt persisted before launch).
        chat.submit("Draft for Alex", to: routeA)
        try await waitUntil { chat.pending[routeA]?.error != nil }
        let requestID = try XCTUnwrap(capturedRequestID)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)

        // Simulate app termination & relaunch: fresh VoiceSessionController with empty ChatStore memory.
        let relaunched = h.reinstantiate()
        relaunched.connection.assistantProjectId = "p"
        let reloadedTaskA = try XCTUnwrap(relaunched.routineTasks.task(for: taskA.identity))
        let reloadedReceipt = try XCTUnwrap(relaunched.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertEqual(reloadedReceipt.clientRequestId, requestID)

        let recoveryRoute = try XCTUnwrap(relaunched.chat.openRoutineTask(reloadedTaskA))
        XCTAssertEqual(recoveryRoute.destination, .routineTask(reloadedTaskA.id))
        XCTAssertTrue(relaunched.chat.isReadOnlyTaskRecovery(recoveryRoute))
        // Must NOT seed a fresh draft while recovery is unresolved.
        XCTAssertNil(relaunched.chat.drafts[recoveryRoute])

        // 1. Lookup miss (still in flight) -> stays unresolved, never auto-relaunches.
        listMode = "miss"
        await relaunched.chat.checkPendingTaskLaunch(for: recoveryRoute)
        XCTAssertNil(relaunched.routineTasks.task(for: taskA.identity)?.linkedThreadId)
        XCTAssertNotNil(relaunched.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertNotNil(relaunched.chat.routineTaskRecoveryNotices[recoveryRoute])
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)

        // 2. Ambiguous lookup (2 candidates) -> refuses to link, stays unresolved, never auto-relaunches.
        listMode = "ambiguous"
        await relaunched.chat.checkPendingTaskLaunch(for: recoveryRoute)
        XCTAssertNil(relaunched.routineTasks.task(for: taskA.identity)?.linkedThreadId)
        XCTAssertNotNil(relaunched.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)

        // 3. Wrong project in lookup -> refuses to link, stays unresolved.
        listMode = "wrong_project"
        await relaunched.chat.checkPendingTaskLaunch(for: recoveryRoute)
        XCTAssertNil(relaunched.routineTasks.task(for: taskA.identity)?.linkedThreadId)
        XCTAssertNotNil(relaunched.routineTasks.pendingLaunch(for: taskA.identity))

        // 4. Unique verified match -> links atomically, removes receipt, navigates to thread, STILL exactly 1 launch!
        listMode = "matched"
        await relaunched.chat.checkPendingTaskLaunch(for: recoveryRoute)
        let recovered = try XCTUnwrap(relaunched.routineTasks.task(for: taskA.identity))
        XCTAssertEqual(recovered.linkedThreadId, "t-accepted")
        XCTAssertEqual(recovered.handledVersion, 1)
        XCTAssertEqual(recovered.section, .inThread)
        XCTAssertNil(relaunched.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertEqual(relaunched.chat.chatRoute?.destination, .thread("t-accepted"))
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)

        // 5. Explicit abandonment after restart removes receipt and enables editing a fresh request.
        _ = try await relaunched.routineTasks.recordPendingLaunch(
            identity: taskB.identity, submittedVersion: 1, clientRequestId: "unresolved-b"
        )
        let routeB = try XCTUnwrap(relaunched.chat.openRoutineTask(try XCTUnwrap(relaunched.routineTasks.task(for: taskB.identity))))
        XCTAssertTrue(relaunched.chat.isReadOnlyTaskRecovery(routeB))
        await relaunched.chat.abandonPendingTaskLaunch(for: routeB, editAfterAbandon: true)
        XCTAssertNil(relaunched.routineTasks.pendingLaunch(for: taskB.identity))
        XCTAssertFalse(relaunched.chat.isReadOnlyTaskRecovery(routeB))
        XCTAssertEqual(relaunched.chat.drafts[routeB], taskB.draftPrompt(language: .englishUS))
    }

    @MainActor
    func testFailedLinkWriteKeepsReceiptAndDraftAndRecoversWithoutSecondLaunch() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)
        let chat = h.controller.chat

        // Scenario 1: In-memory recovery after failed link write (0 second launches).
        let routeA = try XCTUnwrap(chat.openRoutineTask(taskA))
        chat.drafts[routeA] = "Confirmed launch with failed link write"

        var failedLinkPersistence = false
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_thread_launch":
                if !failedLinkPersistence {
                    failedLinkPersistence = true
                    h.persistence.failNextSave(with: TestStorageError.diskFull)
                }
                return ["result": ["structuredContent": ["threadId": "t-link-fail", "projectId": "p", "status": "starting"]]]
            case "t3_thread_list":
                if let reqId = args["clientRequestId"] as? String {
                    return ["result": ["structuredContent": ["threads": [[
                        "threadId": "t-link-fail-relaunch", "projectId": "p", "title": taskB.title,
                        "status": "running", "clientRequestId": reqId, "settled": false
                    ]]]]]
                }
                return ["result": ["structuredContent": ["threads": []]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        chat.submit("Confirmed launch with failed link write", to: routeA)
        try await waitUntil { chat.pending[routeA]?.error != nil }

        // Link write failed: pending receipt stays on disk, link is nil, draft is NOT cleared!
        XCTAssertNil(h.controller.routineTasks.task(for: taskA.identity)?.linkedThreadId)
        XCTAssertNotNil(h.controller.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertEqual(chat.drafts[routeA], "Confirmed launch with failed link write")
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)

        // Check Again (or Retry) finishes saving the link with ZERO extra launches!
        await chat.checkPendingTaskLaunch(for: routeA)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskA.identity)?.linkedThreadId, "t-link-fail")
        XCTAssertNil(h.controller.routineTasks.pendingLaunch(for: taskA.identity))
        XCTAssertNil(chat.drafts[routeA])
        XCTAssertEqual(chat.chatRoute?.destination, .thread("t-link-fail"))
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 1)

        // Scenario 2: Crash right after failed link write -> relaunch -> lookup recovers with 0 extra launches.
        let routeB = try XCTUnwrap(chat.openRoutineTask(taskB))
        var failedSecond = false
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_thread_launch":
                if !failedSecond {
                    failedSecond = true
                    h.persistence.failNextSave(with: TestStorageError.diskFull)
                }
                return ["result": ["structuredContent": ["threadId": "t-link-fail-relaunch", "projectId": "p", "status": "starting"]]]
            case "t3_thread_list":
                if let reqId = args["clientRequestId"] as? String {
                    return ["result": ["structuredContent": ["threads": [[
                        "threadId": "t-link-fail-relaunch", "projectId": "p", "title": taskB.title,
                        "status": "running", "clientRequestId": reqId, "settled": false
                    ]]]]]
                }
                return ["result": ["structuredContent": ["threads": []]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        chat.submit("Second failed link write", to: routeB)
        try await waitUntil { chat.pending[routeB]?.error != nil }
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 2)

        let relaunched = h.reinstantiate()
        relaunched.connection.assistantProjectId = "p"
        let reloadedB = try XCTUnwrap(relaunched.routineTasks.task(for: taskB.identity))
        let recoveryB = try XCTUnwrap(relaunched.chat.openRoutineTask(reloadedB))
        await relaunched.chat.checkPendingTaskLaunch(for: recoveryB)
        XCTAssertEqual(relaunched.routineTasks.task(for: taskB.identity)?.linkedThreadId, "t-link-fail-relaunch")
        XCTAssertNil(relaunched.routineTasks.pendingLaunch(for: taskB.identity))
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_launch" }.count, 2)
    }

    // MARK: - Linked Thread Resolution & Guarded Settlement

    @MainActor
    private func linkTask(
        _ task: RoutineTaskRecord,
        to threadId: String,
        in controller: VoiceSessionController,
        assumedInitiallyUnsettled: Bool = true
    ) async throws {
        let reqID = "link-\(UUID().uuidString)"
        _ = try await controller.routineTasks.recordPendingLaunch(
            identity: task.identity,
            submittedVersion: task.version,
            clientRequestId: reqID
        )
        _ = try await controller.routineTasks.confirmThreadLaunch(
            identity: task.identity,
            threadId: threadId,
            submittedVersion: task.version,
            assumedInitiallyUnsettled: assumedInitiallyUnsettled,
            clientRequestId: reqID
        )
    }

    @MainActor
    func testLinkedThreadOutsideLatest40UsesRecentFirstResolvesOnDemandCachesInAccountAndAppliesTransitionOnce() async throws {
        let h = try makeHarness()
        let (taskIn40, taskOutside40) = try await seedTwoOpenTasks(in: h)
        try await linkTask(taskIn40, to: "t-recent-1", in: h.controller, assumedInitiallyUnsettled: true)
        try await linkTask(taskOutside40, to: "t-old-45", in: h.controller, assumedInitiallyUnsettled: true)

        var oldThreadPayload: TaskJSON = [
            "threadId": "t-old-45",
            "projectId": "p",
            "title": taskOutside40.title,
            "status": "running",
            "settled": false,
            "archived": false,
            "updatedAt": "2026-12-21T08:00:00Z"
        ]
        var recentThreads: [TaskJSON] = [
            [
                "threadId": "t-recent-1",
                "projectId": "p",
                "title": taskIn40.title,
                "status": "waiting",
                "settled": false,
                "archived": false,
                "updatedAt": "2026-12-21T08:00:00Z"
            ]
        ]

        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": []]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": recentThreads]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? ""
                if tid == "t-old-45" {
                    return ["result": ["structuredContent": ["thread": oldThreadPayload, "view": "messages", "items": []]]]
                }
                return ["result": ["structuredContent": ["thread": ["threadId": tid, "projectId": "p"], "view": "messages", "items": []]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // 1. Recent thread uses summary directly (no t3_thread_read for linked status);
        //    older thread outside latest 40 is resolved on demand by ID.
        h.host.clearCalls()
        await h.controller.refreshWorkspace(silent: true)

        let readIDs = h.host.recordedCalls.filter { $0.tool == "t3_thread_read" }.compactMap { $0.args["threadId"] as? String }
        XCTAssertTrue(readIDs.contains("t-old-45"))
        // Verify recent thread status came from summary without an extra status read (preview read for waiting thread is separate).
        let in40Record = try XCTUnwrap(h.controller.routineTasks.task(for: taskIn40.identity))
        XCTAssertEqual(in40Record.section, .inThread)
        XCTAssertEqual(in40Record.linkedThreadSnapshot?.settled, false)
        XCTAssertEqual(in40Record.linkedThreadSnapshot?.status, "waiting")
        XCTAssertEqual(in40Record.linkedThreadDisplayStatus, .needsInput)
        XCTAssertEqual(h.controller.routineTasks.linkedThreadStatusLabel(for: taskIn40.identity), "Needs input")

        let outside40Record = try XCTUnwrap(h.controller.routineTasks.task(for: taskOutside40.identity))
        XCTAssertEqual(outside40Record.section, .inThread)
        XCTAssertEqual(outside40Record.linkedThreadSnapshot?.settled, false)
        XCTAssertEqual(outside40Record.linkedThreadSnapshot?.status, "running")
        XCTAssertEqual(outside40Record.linkedThreadDisplayStatus, .working)
        XCTAssertEqual(h.controller.routineTasks.linkedThreadStatusLabel(for: taskOutside40.identity), "Working")

        // A list row can signal input while the run is active, without a request count.
        recentThreads[0]["status"] = "running"
        recentThreads[0]["waitingForInput"] = true
        recentThreads[0]["archived"] = nil
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskIn40.identity)?.linkedThreadDisplayStatus, .needsInput)
        XCTAssertEqual(h.controller.chat.assistantThreads.first { $0.id == "t-recent-1" }?.needsAction, true)

        // 2. Newly observed transition to settled on t-old-45 settles taskOutside40 ONCE.
        oldThreadPayload["status"] = "completed"
        oldThreadPayload["settled"] = true
        oldThreadPayload["settledAt"] = "2026-12-21T09:00:00Z"
        oldThreadPayload["updatedAt"] = "2026-12-21T09:00:00Z"
        recentThreads[0]["waitingForInput"] = false

        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskIn40.identity)?.linkedThreadDisplayStatus, .working)
        let settledOutside = try XCTUnwrap(h.controller.routineTasks.task(for: taskOutside40.identity))
        XCTAssertEqual(settledOutside.triageState, .settled)
        XCTAssertEqual(settledOutside.section, .settled)
        XCTAssertEqual(settledOutside.acknowledgedVersion, 1)
        XCTAssertNil(settledOutside.handledVersion)
        XCTAssertEqual(settledOutside.linkedThreadSnapshot?.settled, true)
        XCTAssertEqual(settledOutside.linkedThreadSnapshot?.settledAt, "2026-12-21T09:00:00Z")
        let firstDecisionAt = settledOutside.lastDecisionAt

        // 3. Repeated settled snapshots (silent & explicit refresh) leave task settled with zero churn.
        let savesBeforeRepeat = h.persistence.saveCount
        await h.controller.refreshWorkspace(silent: false)
        let afterRepeat = try XCTUnwrap(h.controller.routineTasks.task(for: taskOutside40.identity))
        XCTAssertEqual(afterRepeat.triageState, .settled)
        XCTAssertEqual(afterRepeat.lastDecisionAt, firstDecisionAt)
        XCTAssertEqual(h.persistence.saveCount, savesBeforeRepeat)

        // 4. Cached confirmed state persists in the right account and is isolated from another account.
        let relaunched = h.reinstantiate()
        relaunched.connection.assistantProjectId = "p"
        let reloadedOutside = try XCTUnwrap(relaunched.routineTasks.task(for: taskOutside40.identity))
        XCTAssertEqual(reloadedOutside.linkedThreadSnapshot?.settled, true)
        XCTAssertEqual(reloadedOutside.linkedThreadSnapshot?.settledAt, "2026-12-21T09:00:00Z")
        XCTAssertEqual(reloadedOutside.linkedThreadAvailability, .available)

        let otherServer = T3InstanceConfig(name: "Secondary", baseURLString: "https://other-\(UUID().uuidString.lowercased()).invalid", authMode: .bearerToken)
        relaunched.connection.instances.append(otherServer)
        try T3OAuthClient(secretStore: h.secrets, session: h.session).saveBearerToken("other-tok", for: otherServer.id)
        relaunched.connection.selectInstance(otherServer)
        relaunched.connection.assistantProjectId = "p"
        XCTAssertTrue(relaunched.routineTasks.scopedLinks().isEmpty)
        XCTAssertNil(relaunched.routineTasks.task(for: taskOutside40.identity))
    }

    @MainActor
    func testFirstSettledObservationAfterLaunchWithoutStatusKeepsTaskOpen() async throws {
        let h = try makeHarness()
        let (task, _) = try await seedTwoOpenTasks(in: h)
        let chat = h.controller.chat
        chat.onRefreshWorkspace = nil
        let route = try XCTUnwrap(chat.openRoutineTask(task))
        h.host.scriptedResponder = { tool, _ in
            if tool == "t3_project_list" {
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            }
            return ["result": ["structuredContent": ["threadId": "new", "projectId": "p", "status": "starting"]]]
        }
        chat.submit("Review", to: route)
        try await waitUntil { chat.pending[route] == nil }
        let store = h.controller.routineTasks
        await store.syncLinkedThreadStatuses(threadSummaries: [
            T3ThreadSummary(id: "new", title: "Test", projectId: "p", settled: true)
        ])
        let current = try XCTUnwrap(store.task(for: task.identity))
        XCTAssertEqual(current.section, .inThread)
        XCTAssertEqual(current.linkedThreadDisplayStatus, .statusUnavailable)
    }

    @MainActor
    func testMissingStatusFieldsInSummaryReadAndLaunchRecoveryShowStatusUnavailableAndRetry() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)

        // Part 1: Launch lookup recovery with OMITTED settled field must NOT assume explicit false.
        let routeA = try XCTUnwrap(h.controller.chat.openRoutineTask(taskA))
        var failLaunchOnce = true
        let threadAReadPayload: TaskJSON = [
            "threadId": "t-recovered-omitted",
            "projectId": "p",
            "title": taskA.title,
            "status": "completed",
            "settled": true,
            "settledAt": "2026-12-21T09:10:00Z"
        ]
        var recentThreads: [TaskJSON] = []

        h.host.scriptedError = { tool, _ in
            if tool == "t3_thread_launch", failLaunchOnce {
                failLaunchOnce = false
                return URLError(.timedOut)
            }
            return nil
        }
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": []]]]
            case "t3_thread_list":
                if let reqId = args["clientRequestId"] as? String {
                    // Intentionally OMIT `settled` and `settledAt`!
                    return ["result": ["structuredContent": ["threads": [[
                        "threadId": "t-recovered-omitted", "projectId": "p",
                        "title": taskA.title, "status": "running", "clientRequestId": reqId
                    ]]]]]
                }
                return ["result": ["structuredContent": ["threads": recentThreads]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? ""
                if tid == "t-recovered-omitted" {
                    return ["result": ["structuredContent": ["thread": threadAReadPayload, "view": "messages", "items": []]]]
                }
                return ["result": ["structuredContent": ["thread": ["threadId": tid, "projectId": "p", "status": "completed"], "view": "messages", "items": []]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        h.controller.chat.submit("Launch and recover", to: routeA)
        try await waitUntil { h.controller.chat.pending[routeA]?.error != nil }
        await h.controller.chat.checkPendingTaskLaunch(for: routeA)

        // Because lookup omitted `settled`, handlingSawUnsettledThread must be FALSE -> first settled:true observation is ambiguous!
        let recoveredA = try XCTUnwrap(h.controller.routineTasks.task(for: taskA.identity))
        XCTAssertEqual(recoveredA.linkedThreadId, "t-recovered-omitted")
        XCTAssertEqual(recoveredA.section, .inThread)
        XCTAssertEqual(recoveredA.triageState, .open)
        XCTAssertFalse(recoveredA.handlingSawUnsettledThread)
        XCTAssertTrue(recoveredA.isLinkedThreadStatusUnavailable)
        XCTAssertEqual(h.controller.routineTasks.linkedThreadStatusLabel(for: taskA.identity), "Status unavailable")

        // Part 2: Summary in recent list omits `settled` AND `t3_thread_read` also omits `settled` -> Status unavailable, task intact!
        try await linkTask(taskB, to: "t-missing-fields", in: h.controller, assumedInitiallyUnsettled: false)
        recentThreads = [[
            "threadId": "t-missing-fields",
            "projectId": "p",
            "title": taskB.title,
            "status": "completed"
            // No settled, settledAt, or archived!
        ]]
        await h.controller.refreshWorkspace(silent: true)
        let missingB = try XCTUnwrap(h.controller.routineTasks.task(for: taskB.identity))
        XCTAssertEqual(missingB.section, .inThread)
        XCTAssertEqual(missingB.triageState, .open)
        XCTAssertFalse(missingB.handlingSawUnsettledThread)
        XCTAssertTrue(missingB.isLinkedThreadStatusUnavailable)
        XCTAssertEqual(missingB.linkedThreadDisplayStatus, .statusUnavailable)
        XCTAssertEqual(h.controller.routineTasks.linkedThreadStatusLabel(for: taskB.identity), "Status unavailable")

        // Part 3: Explicit retry recovers when host returns explicit settled: false, then transitions cleanly once settled.
        var retryPayload: TaskJSON = [
            "threadId": "t-missing-fields",
            "projectId": "p",
            "title": taskB.title,
            "status": "completed",
            "settled": false,
            "archived": false,
            "updatedAt": "2026-12-21T09:15:00Z"
        ]
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_thread_read":
                if args["threadId"] as? String == "t-missing-fields" {
                    return ["result": ["structuredContent": ["thread": retryPayload, "view": "messages", "items": []]]]
                }
                return ["result": ["structuredContent": ["thread": threadAReadPayload, "view": "messages", "items": []]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        let availability = await h.controller.routineTasks.retryLinkedThreadStatus(for: taskB.identity)
        XCTAssertEqual(availability, .available)
        let recoveredB = try XCTUnwrap(h.controller.routineTasks.task(for: taskB.identity))
        XCTAssertFalse(recoveredB.isLinkedThreadStatusUnavailable)
        XCTAssertTrue(recoveredB.handlingSawUnsettledThread)
        XCTAssertEqual(recoveredB.linkedThreadDisplayStatus, .ready)
        XCTAssertEqual(h.controller.routineTasks.linkedThreadStatusLabel(for: taskB.identity), "Ready")

        // Failed read leaves task intact and surfaces Status unavailable again.
        h.host.scriptedError = { tool, _ in tool == "t3_thread_read" ? URLError(.cannotConnectToHost) : nil }
        let failedAvail = await h.controller.routineTasks.retryLinkedThreadStatus(for: taskB.identity)
        XCTAssertEqual(failedAvail, .unavailable)
        let afterFail = try XCTUnwrap(h.controller.routineTasks.task(for: taskB.identity))
        XCTAssertEqual(afterFail.section, .inThread)
        XCTAssertEqual(afterFail.triageState, .open)
        XCTAssertTrue(afterFail.isLinkedThreadStatusUnavailable)
        XCTAssertEqual(h.controller.routineTasks.linkedThreadStatusLabel(for: taskB.identity), "Status unavailable")

        // Retry after recovery with settled: true now transitions cleanly once.
        h.host.scriptedError = nil
        retryPayload["settled"] = true
        retryPayload["settledAt"] = "2026-12-21T09:20:00Z"
        retryPayload["updatedAt"] = "2026-12-21T09:20:00Z"
        let finalAvail = await h.controller.routineTasks.retryLinkedThreadStatus(for: taskB.identity)
        XCTAssertEqual(finalAvail, .available)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskB.identity)?.section, .settled)
    }

    @MainActor
    func testCrossProjectDataAndRejectedOrUnverifiedOrganizeLeaveTaskIntact() async throws {
        let h = try makeHarness()
        let (taskA, taskB) = try await seedTwoOpenTasks(in: h)
        try await linkTask(taskA, to: "t-cross", in: h.controller, assumedInitiallyUnsettled: true)
        try await linkTask(taskB, to: "t-reject", in: h.controller, assumedInitiallyUnsettled: true)

        // 1. Cross-project summary in threadSummaries is ignored; cross-project t3_thread_read is rejected.
        var readProject = "other-project"
        var organizeMode = "reject"
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": []]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [
                    ["threadId": "t-cross", "projectId": "other-project", "title": "Foreign", "settled": true, "updatedAt": "2026-12-21T09:00:00Z"]
                ]]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? ""
                if tid == "t-cross" {
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": "t-cross", "projectId": readProject, "title": "Foreign", "settled": true, "updatedAt": "2026-12-21T09:00:00Z"],
                        "view": "messages", "items": []
                    ]]]
                }
                return ["result": ["structuredContent": [
                    "thread": ["threadId": tid, "projectId": "p", "title": "Own", "settled": false, "archived": false, "updatedAt": "2026-12-21T09:00:00Z"],
                    "view": "messages", "items": []
                ]]]
            case "t3_thread_organize":
                switch organizeMode {
                case "reject":
                    return ["result": ["isError": true, "structuredContent": ["message": "Organize rejected by host"]]]
                case "wrong_thread":
                    return ["result": ["structuredContent": ["threadId": "some-other-thread", "projectId": "p", "settled": true]]]
                case "wrong_project":
                    return ["result": ["structuredContent": ["threadId": "t-reject", "projectId": "other-project", "settled": true]]]
                case "contradictory":
                    return ["result": ["structuredContent": ["threadId": "t-reject", "projectId": "p", "settled": false]]]
                case "confirm":
                    return ["result": ["structuredContent": ["threadId": "t-reject", "projectId": "p", "settled": true, "settledAt": "2026-12-21T09:30:00Z"]]]
                default:
                    return ["result": ["structuredContent": [:]]]
                }
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        await h.controller.routineTasks.syncLinkedThreadStatuses(
            threadSummaries: [T3ThreadSummary(id: "t-cross", title: "Foreign", projectId: "other-project", settled: true)],
            forceReadAbsent: true
        )
        let crossTask = try XCTUnwrap(h.controller.routineTasks.task(for: taskA.identity))
        XCTAssertEqual(crossTask.section, .inThread)
        XCTAssertEqual(crossTask.triageState, .open)
        XCTAssertNil(crossTask.linkedThreadSnapshot)
        XCTAssertTrue(crossTask.isLinkedThreadStatusUnavailable)

        // Organizing an uncached cross-project thread fails visibly without calling t3_thread_organize.
        h.host.clearCalls()
        let crossOrganize = await h.controller.chat.organizeThread("t-cross", action: .settle)
        XCTAssertFalse(crossOrganize.isConfirmed)
        XCTAssertNotNil(crossOrganize.errorMessage)
        XCTAssertNotNil(h.controller.chat.workspaceError)
        XCTAssertFalse(h.host.calls.contains("t3_thread_organize"))
        XCTAssertEqual(h.controller.routineTasks.task(for: taskA.identity)?.section, .inThread)

        // 2. Rejected and unverified organize actions on an uncached linked thread leave task intact and return visible errors.
        readProject = "p"
        for mode in ["reject", "wrong_thread", "wrong_project", "contradictory", "empty"] {
            organizeMode = mode
            let result = await h.controller.chat.organizeThread("t-reject", action: .settle)
            XCTAssertFalse(result.isConfirmed, "Mode \(mode) should fail")
            XCTAssertNotNil(result.errorMessage, "Mode \(mode) should return visible error")
            XCTAssertNotNil(h.controller.chat.workspaceError)
            let intact = try XCTUnwrap(h.controller.routineTasks.task(for: taskB.identity))
            XCTAssertEqual(intact.section, .inThread, "Mode \(mode) must leave task inThread")
            XCTAssertEqual(intact.triageState, .open)
            XCTAssertEqual(intact.handledVersion, 1)
        }

        // 3. Confirmed organize on an uncached linked thread returns `.confirmed` and settles the actively handled task.
        organizeMode = "confirm"
        let confirmed = await h.controller.chat.organizeThread("t-reject", action: .settle)
        XCTAssertTrue(confirmed.isConfirmed)
        XCTAssertEqual(confirmed.confirmedThread?.id, "t-reject")
        XCTAssertEqual(confirmed.confirmedThread?.settledState, true)
        XCTAssertEqual(confirmed.confirmedThread?.settledAt, "2026-12-21T09:30:00Z")
        let settledB = try XCTUnwrap(h.controller.routineTasks.task(for: taskB.identity))
        XCTAssertEqual(settledB.section, .settled)
        XCTAssertEqual(settledB.triageState, .settled)
        XCTAssertEqual(settledB.acknowledgedVersion, 1)
        XCTAssertNil(settledB.handledVersion)
    }

    @MainActor
    func testConfirmedOrganizationWithFailedLocalWriteKeepsTriageAndReportsFailure() async throws {
        let h = try makeHarness()
        let (first, second) = try await seedTwoOpenTasks(in: h)
        for task in [first, second] {
            try await linkTask(task, to: "shared", in: h.controller, assumedInitiallyUnsettled: true)
        }
        let chat = h.controller.chat
        chat.onRefreshWorkspace = nil
        chat.assistantThreads = [.init(id: "shared", title: "Test", projectId: "p", settled: false)]
        h.host.scriptedResponder = { _, _ in
            ["result": ["structuredContent": ["threadId": "shared", "projectId": "p", "settled": true]]]
        }
        h.persistence.failNextSave(with: TestStorageError.diskFull)
        let result = await chat.organizeThread("shared", action: .settle)
        XCTAssertTrue(result.isConfirmed)
        XCTAssertNotNil(chat.workspaceError)
        XCTAssertEqual(chat.summary(for: "shared")?.settled, true)
        for task in [first, second] {
            XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .inThread)
        }
        await h.controller.routineTasks.syncLinkedThreadStatuses(threadSummaries: chat.assistantThreads)
        for task in [first, second] {
            XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .settled)
        }
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 1)
    }

    @MainActor
    func testManualReopenDeadlineChangeAndLocalTriageSurviveStaleSettledSnapshotsAndStayIndependentOfT3() async throws {
        let h = try makeHarness()
        let (task, _) = try await seedTwoOpenTasks(in: h)
        try await linkTask(task, to: "t-reopen", in: h.controller, assumedInitiallyUnsettled: true)

        var threadState: TaskJSON = [
            "threadId": "t-reopen",
            "projectId": "p",
            "title": task.title,
            "status": "completed",
            "settled": true,
            "settledAt": "2026-12-21T09:00:00Z",
            "archived": false,
            "updatedAt": "2026-12-21T09:00:00Z"
        ]
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": []]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [threadState]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": ["thread": threadState, "view": "messages", "items": []]]]
            case "t3_thread_organize":
                let action = args["action"] as? String ?? ""
                if action == "unsettle" {
                    threadState["settled"] = false
                    threadState.removeValue(forKey: "settledAt")
                    threadState["updatedAt"] = "2026-12-21T09:05:00Z"
                } else if action == "settle" {
                    threadState["settled"] = true
                    threadState["settledAt"] = "2026-12-21T09:10:00Z"
                    threadState["updatedAt"] = "2026-12-21T09:10:00Z"
                }
                return ["result": ["structuredContent": ["thread": threadState]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // 1. Transition to settled via workspace refresh.
        await h.controller.refreshWorkspace(silent: true)
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .settled)

        // 2. Unsettling the T3 conversation does NOT reopen the locally settled task (independent controls).
        let unsettleResult = await h.controller.chat.organizeThread("t-reopen", action: .unsettle)
        XCTAssertTrue(unsettleResult.isConfirmed)
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.triageState, .settled)
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .settled)

        // 3. Re-settle the T3 thread, then manually reopen the task locally -> ZERO T3 calls!
        _ = await h.controller.chat.organizeThread("t-reopen", action: .settle)
        h.host.clearCalls()
        try await h.controller.routineTasks.reopen(identity: task.identity)
        XCTAssertTrue(h.host.calls.isEmpty, "Local reopen must send zero T3 requests")
        let reopened = try XCTUnwrap(h.controller.routineTasks.task(for: task.identity))
        XCTAssertEqual(reopened.section, .open)
        XCTAssertEqual(reopened.triageState, .open)
        XCTAssertNil(reopened.handledVersion)
        XCTAssertEqual(reopened.linkedThreadId, "t-reopen")
        XCTAssertEqual(h.controller.routineTasks.openBadgeCount, 2)

        // 4. Repeated stale settled snapshots (and even another settle organize call) must NOT re-settle the reopened task.
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .open)
        _ = await h.controller.chat.organizeThread("t-reopen", action: .settle)
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .open)

        // 5. Local settle sends zero T3 calls, and a deadline change to v2 returns to Open and survives stale settled snapshots.
        h.host.clearCalls()
        try await h.controller.routineTasks.settle(identity: task.identity, displayedVersion: 1)
        XCTAssertTrue(h.host.calls.isEmpty, "Local settle must send zero T3 requests")
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .settled)

        let wednesday = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-23T17:00:00+02:00"))
        let updateObs = makeObservation(
            runId: "run-wed", ordinal: 2, promptPosition: 3,
            findings: [RoutineTaskFinding(
                itemIndex: 0, source: task.identity.source, threadId: task.identity.threadId, key: task.identity.obligationKey,
                title: task.title, summary: "Deadline moved to Wednesday.", dueAt: wednesday,
                revision: "rev2", action: .draftReply
            )]
        )
        let history = T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [updateObs], nextCursor: updateObs.cursor, latestRunId: updateObs.runId
        )
        try await h.controller.routineTasks.commitHistoryResult(history)
        let v2 = try XCTUnwrap(h.controller.routineTasks.task(for: task.identity))
        XCTAssertEqual(v2.version, 2)
        XCTAssertEqual(v2.section, .open)
        XCTAssertTrue(v2.isUpdated)
        XCTAssertEqual(v2.linkedThreadId, "t-reopen")

        await h.controller.refreshWorkspace(silent: false)
        let v2AfterRefresh = try XCTUnwrap(h.controller.routineTasks.task(for: task.identity))
        XCTAssertEqual(v2AfterRefresh.section, .open)
        XCTAssertTrue(v2AfterRefresh.isUpdated)
        XCTAssertEqual(v2AfterRefresh.linkedThreadSnapshot?.settled, true)
    }

    @MainActor
    func testExplicitArchivalEndsActiveHandlingPreservesLinkAndDecisionWithoutMutingFutureFindings() async throws {
        let h = try makeHarness()
        let (taskViaRead, taskViaOrganize) = try await seedTwoOpenTasks(in: h)
        try await linkTask(taskViaRead, to: "t-arch-read", in: h.controller, assumedInitiallyUnsettled: true)
        try await linkTask(taskViaOrganize, to: "t-arch-org", in: h.controller, assumedInitiallyUnsettled: true)

        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": []]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": []]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? ""
                if tid == "t-arch-read" {
                    return ["result": ["structuredContent": [
                        "thread": [
                            "threadId": "t-arch-read", "projectId": "p", "title": taskViaRead.title,
                            "status": "completed", "settled": true, "archived": true,
                            "archivedAt": "2026-12-21T10:00:00Z", "updatedAt": "2026-12-21T10:00:00Z"
                        ],
                        "view": "messages", "items": []
                    ]]]
                }
                return ["result": ["structuredContent": [
                    "thread": [
                        "threadId": tid, "projectId": "p", "title": taskViaOrganize.title,
                        "status": "completed", "settled": true, "archived": false,
                        "updatedAt": "2026-12-21T10:00:00Z"
                    ],
                    "view": "messages", "items": []
                ]]]
            case "t3_thread_organize":
                let tid = args["threadId"] as? String ?? ""
                return ["result": ["structuredContent": [
                    "threadId": tid, "projectId": "p", "archived": true,
                    "archivedAt": "2026-12-21T10:05:00Z", "updatedAt": "2026-12-21T10:05:00Z"
                ]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // 1. Explicit archival observed via on-demand t3_thread_read ends active handling, keeps link & local open decision.
        let avail = await h.controller.routineTasks.retryLinkedThreadStatus(for: taskViaRead.identity)
        XCTAssertEqual(avail, .available)
        let afterReadArch = try XCTUnwrap(h.controller.routineTasks.task(for: taskViaRead.identity))
        XCTAssertEqual(afterReadArch.triageState, .open)
        XCTAssertEqual(afterReadArch.section, .open)
        XCTAssertNil(afterReadArch.handledVersion)
        XCTAssertEqual(afterReadArch.linkedThreadId, "t-arch-read")
        XCTAssertEqual(afterReadArch.linkedThreadSnapshot?.archived, true)
        XCTAssertEqual(afterReadArch.linkedThreadDisplayStatus, .archived)

        // 2. Explicit archival via uncached ChatStore.organizeThread(.archive) also ends active handling without muting.
        let orgResult = await h.controller.chat.organizeThread("t-arch-org", action: .archive)
        XCTAssertTrue(orgResult.isConfirmed)
        XCTAssertEqual(orgResult.confirmedThread?.archivedState, true)
        let afterOrgArch = try XCTUnwrap(h.controller.routineTasks.task(for: taskViaOrganize.identity))
        XCTAssertEqual(afterOrgArch.triageState, .open)
        XCTAssertEqual(afterOrgArch.section, .open)
        XCTAssertNil(afterOrgArch.handledVersion)
        XCTAssertEqual(afterOrgArch.linkedThreadId, "t-arch-org")
        XCTAssertEqual(afterOrgArch.linkedThreadSnapshot?.archived, true)

        // 3. Future findings for both tasks are NOT muted (unlike local task archive).
        let newDue = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-24"))
        let nextRun = makeObservation(
            runId: "run-after-arch", ordinal: 2, promptPosition: 3,
            findings: [
                RoutineTaskFinding(
                    itemIndex: 0, source: taskViaRead.identity.source, threadId: taskViaRead.identity.threadId, key: taskViaRead.identity.obligationKey,
                    title: taskViaRead.title, dueAt: newDue, revision: "rev-arch-2", action: .draftReply
                ),
                RoutineTaskFinding(
                    itemIndex: 1, source: taskViaOrganize.identity.source, threadId: taskViaOrganize.identity.threadId, key: taskViaOrganize.identity.obligationKey,
                    title: taskViaOrganize.title, dueAt: newDue, revision: "rev-arch-2b", action: .review
                )
            ]
        )
        let hist = T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [nextRun], nextCursor: nextRun.cursor, latestRunId: nextRun.runId
        )
        try await h.controller.routineTasks.commitHistoryResult(hist)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskViaRead.identity)?.version, 2)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskViaRead.identity)?.triageState, .open)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskViaRead.identity)?.isUpdated, true)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskViaOrganize.identity)?.version, 2)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskViaOrganize.identity)?.triageState, .open)
        XCTAssertEqual(h.controller.routineTasks.task(for: taskViaOrganize.identity)?.isUpdated, true)
    }

    @MainActor
    func testViewingThreadCompletedReplyAndDelayedSettlementOfOlderVersionLeaveTaskIntact() async throws {
        let h = try makeHarness()
        let (task, _) = try await seedTwoOpenTasks(in: h)
        try await linkTask(task, to: "t-delayed", in: h.controller, assumedInitiallyUnsettled: true)

        var replyCompleted = false
        var settledOnServer = false
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": []]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [[
                    "threadId": "t-delayed", "projectId": "p", "title": task.title,
                    "status": replyCompleted ? "completed" : "running",
                    "settled": settledOnServer,
                    "settledAt": settledOnServer ? "2026-12-21T10:30:00Z" : NSNull(),
                    "archived": false,
                    "updatedAt": settledOnServer ? "2026-12-21T10:30:00Z" : "2026-12-21T10:00:00Z"
                ]]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": [
                        "threadId": "t-delayed", "projectId": "p", "title": task.title,
                        "status": replyCompleted ? "completed" : "running",
                        "settled": settledOnServer,
                        "archived": false,
                        "updatedAt": "2026-12-21T10:00:00Z",
                        "latestRunId": "run-chat-1"
                    ],
                    "view": "messages",
                    "items": replyCompleted ? [[
                        "itemId": "m-reply", "position": 2, "role": "assistant", "runId": "run-chat-1",
                        "text": "Here is your draft reply."
                    ]] : []
                ]]]
            case "t3_thread_organize":
                settledOnServer = true
                return ["result": ["structuredContent": [
                    "threadId": "t-delayed", "projectId": "p",
                    "settled": true, "settledAt": "2026-12-21T10:30:00Z", "updatedAt": "2026-12-21T10:30:00Z"
                ]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // 1. Viewing the thread in Chat (open + loadChat + resolveSummary) changes NO task state.
        h.controller.chat.openThreadInChat("t-delayed")
        let route = try XCTUnwrap(h.controller.chat.chatRoute)
        await h.controller.chat.loadChat(route)
        await h.controller.chat.resolveSummary(for: route)
        XCTAssertEqual(h.controller.chat.summary(for: "t-delayed")?.id, "t-delayed")
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .inThread)
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.triageState, .open)

        // 2. Receiving a completed model reply changes NO task triage state.
        h.controller.chat.upsertWatchedThread(WatchedThread(
            instanceId: h.server.id, instanceName: h.server.name,
            threadId: "t-delayed", title: task.title, lastKnownStatus: "running",
            expectedRunId: "run-chat-1"
        ))
        replyCompleted = true
        await h.controller.pollWatchedThreads()
        let afterReply = try XCTUnwrap(h.controller.routineTasks.task(for: task.identity))
        XCTAssertEqual(afterReply.triageState, .open)
        XCTAssertEqual(afterReply.section, .inThread)
        XCTAssertEqual(afterReply.handledVersion, 1)
        XCTAssertEqual(afterReply.linkedThreadDisplayStatus, .ready)

        // 3. Delayed settlement of older version: hold t3_thread_organize(.settle) for v1 mid-flight,
        //    update task to v2 before the organize response returns -> v2 MUST stay Open + Updated!
        let organizeHeld = h.host.holdNextResponse(matching: { tool, _ in tool == "t3_thread_organize" })
        let settleTask = Task {
            await h.controller.chat.organizeThread("t-delayed", action: .settle)
        }
        await fulfillment(of: [organizeHeld], timeout: 3)

        let wednesday = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-23T17:00:00+02:00"))
        let v2Obs = makeObservation(
            runId: "run-v2-midflight", ordinal: 2, promptPosition: 3,
            findings: [RoutineTaskFinding(
                itemIndex: 0, source: task.identity.source, threadId: task.identity.threadId, key: task.identity.obligationKey,
                title: task.title, summary: "Moved to Wednesday.", dueAt: wednesday,
                revision: "rev-midflight", action: .draftReply
            )]
        )
        try await h.controller.routineTasks.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [v2Obs], nextCursor: v2Obs.cursor, latestRunId: v2Obs.runId
        ))
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.version, 2)
        XCTAssertEqual(h.controller.routineTasks.task(for: task.identity)?.section, .open)

        h.host.release()
        let orgResult = await settleTask.value
        XCTAssertTrue(orgResult.isConfirmed)

        let finalTask = try XCTUnwrap(h.controller.routineTasks.task(for: task.identity))
        XCTAssertEqual(finalTask.version, 2)
        XCTAssertEqual(finalTask.triageState, .open)
        XCTAssertEqual(finalTask.section, .open)
        XCTAssertTrue(finalTask.isUpdated)
        XCTAssertNil(finalTask.handledVersion)
        XCTAssertEqual(finalTask.linkedThreadId, "t-delayed")
        XCTAssertEqual(finalTask.linkedThreadSnapshot?.settled, true)
    }

    @MainActor
    func testActiveAndPausedRoutineOutputThreadsRemainProtectedFromArchiveEvenWhenUncached() async throws {
        let h = try makeHarness()
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [
                    [
                        "scheduledTaskId": "r-active", "projectId": "p", "title": "Active Routine",
                        "enabled": true, "boundThreadId": "t-routine-active",
                        "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                    ],
                    [
                        "scheduledTaskId": "r-paused", "projectId": "p", "title": "Paused Routine",
                        "enabled": false, "boundThreadId": "t-routine-paused",
                        "schedule": ["type": "fixed_time", "timeOfDay": "08:00"]
                    ]
                ]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": []]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? ""
                return ["result": ["structuredContent": [
                    "thread": [
                        "threadId": tid, "projectId": "p", "title": "Routine Output",
                        "status": "completed", "settled": true, "archived": false
                    ],
                    "view": "messages", "items": []
                ]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // Neither routine output thread is cached in assistantThreads or routinesStore yet!
        XCTAssertTrue(h.controller.chat.assistantThreads.isEmpty)
        XCTAssertTrue(h.controller.routinesStore.routines.isEmpty)

        // 1. Uncached active routine output thread cannot be archived.
        h.host.clearCalls()
        let activeResult = await h.controller.chat.organizeThread("t-routine-active", action: .archive)
        XCTAssertFalse(activeResult.isConfirmed)
        XCTAssertNotNil(activeResult.errorMessage)
        XCTAssertNotNil(h.controller.chat.workspaceError)
        XCTAssertFalse(h.host.calls.contains("t3_thread_organize"))

        // 2. Uncached paused routine output thread cannot be archived either.
        h.host.clearCalls()
        let pausedResult = await h.controller.chat.organizeThread("t-routine-paused", action: .archive)
        XCTAssertFalse(pausedResult.isConfirmed)
        XCTAssertNotNil(pausedResult.errorMessage)
        XCTAssertNotNil(h.controller.chat.workspaceError)
        XCTAssertFalse(h.host.calls.contains("t3_thread_organize"))

        // 3. Cached routine output threads also remain protected via canArchiveThread & organizeThread.
        let activeSummary = T3ThreadSummary(id: "t-routine-active", title: "Active Routine", projectId: "p", settled: true)
        let pausedSummary = T3ThreadSummary(id: "t-routine-paused", title: "Paused Routine", projectId: "p", settled: true)
        XCTAssertFalse(h.controller.chat.canArchiveThread(activeSummary))
        XCTAssertFalse(h.controller.chat.canArchiveThread(pausedSummary))
        h.controller.chat.assistantThreads = [activeSummary, pausedSummary]
        h.host.clearCalls()
        let cachedActiveResult = await h.controller.chat.organizeThread("t-routine-active", action: .archive)
        let cachedPausedResult = await h.controller.chat.organizeThread("t-routine-paused", action: .archive)
        XCTAssertFalse(cachedActiveResult.isConfirmed)
        XCTAssertFalse(cachedPausedResult.isConfirmed)
        XCTAssertFalse(h.host.calls.contains("t3_thread_organize"))
        XCTAssertEqual(h.controller.chat.assistantThreads, [activeSummary, pausedSummary])
    }

    // MARK: - Tasks Tab, Section Membership, Badges, States & Route Selection

    @MainActor
    func testTasksTabOrderingBadgesSectionMembershipAndOpenSorting() async throws {
        XCTAssertEqual([AssistantTab.chat.rawValue, AssistantTab.tasks.rawValue, AssistantTab.routines.rawValue], [0, 1, 2])

        let h = try makeHarness()
        let baseNow = Date(timeIntervalSince1970: 1_797_940_800) // 2026-12-22 12:00:00Z
        h.controller.now = { baseNow }
        let store = h.controller.routineTasks
        let scope = try XCTUnwrap(store.activeScope)

        // Chat badge counts actionable conversations independently of Tasks.
        h.controller.chat.assistantThreads = [
            T3ThreadSummary(id: "t-wait", title: "Needs reply", status: "waiting", projectId: "p", settled: false),
            T3ThreadSummary(id: "t-done", title: "Done", status: "completed", projectId: "p", settled: false)
        ]
        XCTAssertEqual(h.controller.chat.actionableCount, 1)

        // Seed 7 tasks + 1 run-local suggestion across two runs.
        let overdueFinding = try makeFinding(
            index: 0, threadId: "thOverdue", keyRaw: "msgOverdue:reply",
            title: "Overdue booking", dueAtRaw: "2026-12-21T10:00:00Z", revision: "rev-o1"
        )
        let soonFinding = try makeFinding(
            index: 1, threadId: "thSoon", keyRaw: "msgSoon:reply",
            title: "Soon deadline", dueAtRaw: "2026-12-23T09:00:00Z", revision: "rev-s1"
        )
        let laterFinding = try makeFinding(
            index: 2, threadId: "thLater", keyRaw: "msgLater:reply",
            title: "Later deadline", dueAtRaw: "2026-12-25T17:00:00Z", revision: "rev-l1"
        )
        let updatedLinkedFinding = try makeFinding(
            index: 3, threadId: "thUpdated", keyRaw: "msgUpdated:reply",
            title: "Updated linked task", dueAtRaw: nil, revision: "rev-u1"
        )
        let noDueRecentFinding = try makeFinding(
            index: 4, threadId: "thRecent", keyRaw: "msgRecent:reply",
            title: "No deadline recent", dueAtRaw: nil, revision: "rev-r1"
        )
        let inThreadFinding = try makeFinding(
            index: 5, threadId: "thHandled", keyRaw: "msgHandled:reply",
            title: "Actively handled", dueAtRaw: nil, revision: "rev-h1"
        )
        let settledFinding = try makeFinding(
            index: 6, threadId: "thSettled", keyRaw: "msgSettled:reply",
            title: "Settled item", dueAtRaw: nil, revision: "rev-d1"
        )
        let archivedFinding = try makeFinding(
            index: 7, threadId: "thArchived", keyRaw: "msgArchived:reply",
            title: "Muted item", dueAtRaw: nil, revision: "rev-a1"
        )
        let suggestion = RoutineTaskSuggestion(
            itemIndex: 8, source: try XCTUnwrap(RoutineTaskSource(rawValue: "gmail")), threadId: "thSuggest", key: nil,
            title: "Ambiguous suggestion", summary: "Needs review",
            action: .review, reasons: [.missingOrInvalidKey]
        )

        let obs1 = T3RoutineRunObservation(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            runId: "run-1", ordinal: 1, promptPosition: 1, assistantPosition: 2,
            assistantItemId: "a1", status: "completed",
            startedAt: "2026-12-22T07:30:00Z", completedAt: "2026-12-22T07:31:00Z",
            manual: false, isLatestRun: true, presentationProse: "Briefing",
            outcome: .extracted(RoutineTaskEnvelope(
                version: 1, coverage: .complete, issues: [],
                tasks: [
                    laterFinding, noDueRecentFinding, overdueFinding, soonFinding,
                    updatedLinkedFinding, inThreadFinding, settledFinding, archivedFinding
                ],
                suggestions: [suggestion]
            ))
        )
        try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs1], nextCursor: obs1.cursor, latestRunId: obs1.runId
        ))

        let inThreadId = inThreadFinding.identity(in: scope, routineId: "r-email")
        let updatedLinkedId = updatedLinkedFinding.identity(in: scope, routineId: "r-email")
        let settledId = settledFinding.identity(in: scope, routineId: "r-email")
        let archivedId = archivedFinding.identity(in: scope, routineId: "r-email")

        // Link `inThreadId` (stays In Thread at v1) and `updatedLinkedId` (v1 linked, then updated to v2 -> Open!).
        _ = try await store.recordPendingLaunch(identity: inThreadId, submittedVersion: 1, clientRequestId: "req-in-thread")
        _ = try await store.confirmThreadLaunch(
            identity: inThreadId, threadId: "t-in-thread", submittedVersion: 1,
            assumedInitiallyUnsettled: true, clientRequestId: "req-in-thread"
        )
        _ = try await store.recordPendingLaunch(identity: updatedLinkedId, submittedVersion: 1, clientRequestId: "req-upd-linked")
        _ = try await store.confirmThreadLaunch(
            identity: updatedLinkedId, threadId: "t-upd-linked", submittedVersion: 1,
            assumedInitiallyUnsettled: true, clientRequestId: "req-upd-linked"
        )
        _ = try await store.settle(identity: settledId, displayedVersion: 1)
        _ = try await store.archive(identity: archivedId)

        // Material change on `updatedLinkedId` (rev-u2) -> returns to Open with isUpdated = true, retaining link!
        h.controller.now = { baseNow.addingTimeInterval(60) }
        let updatedV2 = try makeFinding(
            index: 0, threadId: "thUpdated", keyRaw: "msgUpdated:reply",
            title: "Updated linked task", summary: "Changed scope", dueAtRaw: nil, revision: "rev-u2"
        )
        let obs2 = makeObservation(runId: "run-2", ordinal: 2, promptPosition: 3, findings: [updatedV2])
        try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs2], nextCursor: obs2.cursor, latestRunId: obs2.runId
        ))

        let open = store.tasks(in: .open, now: baseNow.addingTimeInterval(60))
        let inThread = store.tasks(in: .inThread, now: baseNow.addingTimeInterval(60))
        let settled = store.tasks(in: .settled, now: baseNow.addingTimeInterval(60))

        // Open sort order: Overdue -> Soonest deadline -> Later deadline -> Updated (linked) -> No deadline recent.
        XCTAssertEqual(open.map(\.title), [
            "Overdue booking",
            "Soon deadline",
            "Later deadline",
            "Updated linked task",
            "No deadline recent"
        ])
        XCTAssertEqual(store.openBadgeCount, 5)
        XCTAssertEqual(inThread.map(\.title), ["Actively handled"])
        XCTAssertEqual(settled.map(\.title), ["Settled item"])
        // Archived muted item is hidden from Open, In Thread, and Settled, and excluded from badge.
        XCTAssertFalse((open + inThread + settled).contains { $0.identity == archivedId })
        // Suggestion is present for routine details, excluded from tasks and badge.
        XCTAssertEqual(store.suggestions(forRoutineId: "r-email", runId: "run-1").count, 1)
        XCTAssertEqual(h.controller.chat.actionableCount, 1)
    }

    @MainActor
    func testTasksPrimaryActionRouteSelectionAndZeroChatLaunchesOnRefreshAndTriage() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let chat = h.controller.chat

        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-email", "projectId": "p", "title": "Important Email",
                    "enabled": true, "boundThreadId": "t-bound", "lastRunStatus": "succeeded",
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_read":
                let tid = args["threadId"] as? String ?? "t-bound"
                if tid == "t-linked-1" {
                    return ["result": ["structuredContent": [
                        "thread": ["threadId": tid, "projectId": "p", "title": "Linked", "status": "waiting", "settled": false, "archived": false],
                        "view": "messages", "items": []
                    ]]]
                }
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-bound", "projectId": "p"],
                    "recentRuns": [],
                    "items": []
                ]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        let f1 = try makeFinding(index: 0, threadId: "th1", keyRaw: "m1:confirm", title: "Fresh task")
        let f2 = try makeFinding(index: 1, threadId: "th2", keyRaw: "m2:review", title: "Pending task")
        let f3 = try makeFinding(index: 2, threadId: "th3", keyRaw: "m3:reply", title: "Linked task")
        let suggestion = RoutineTaskSuggestion(
            itemIndex: 3, source: try XCTUnwrap(RoutineTaskSource(rawValue: "gmail")), threadId: "thSug", key: nil,
            title: "Manual suggestion", action: .review, reasons: [.missingOrInvalidKey]
        )
        let obs = T3RoutineRunObservation(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            runId: "run-1", ordinal: 1, promptPosition: 1, assistantPosition: 2,
            assistantItemId: "a1", status: "completed",
            startedAt: "2026-12-22T07:30:00Z", completedAt: "2026-12-22T07:31:00Z",
            manual: false, isLatestRun: true, presentationProse: "Briefing",
            outcome: .extracted(RoutineTaskEnvelope(
                version: 1, coverage: .complete, issues: [],
                tasks: [f1, f2, f3], suggestions: [suggestion]
            ))
        )
        try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [obs], nextCursor: obs.cursor, latestRunId: obs.runId
        ))

        let scope = try XCTUnwrap(store.activeScope)
        let id1 = f1.identity(in: scope, routineId: "r-email")
        let id2 = f2.identity(in: scope, routineId: "r-email")
        let id3 = f3.identity(in: scope, routineId: "r-email")

        // 1. Fresh open task -> Handle in New Thread -> opens scoped task composer (no launch!).
        h.host.clearCalls()
        let t1 = try XCTUnwrap(store.task(for: id1))
        XCTAssertEqual(TasksPresentation.primaryAction(for: t1, chat: chat), .handleInNewThread)
        h.controller.selectedTab = .tasks
        let route1 = chat.openRoutineTask(t1)
        XCTAssertEqual(route1?.destination, .routineTask(t1.id))
        XCTAssertEqual(h.controller.selectedTab, .chat)

        // 2. Staged draft -> Continue Draft.
        let t1WithDraft = try XCTUnwrap(store.task(for: id1))
        XCTAssertEqual(TasksPresentation.primaryAction(for: t1WithDraft, chat: chat), .continueDraft)

        // 3. Pending launch receipt -> Check Delivery -> opens scoped recovery route.
        _ = try await store.recordPendingLaunch(identity: id2, submittedVersion: 1, clientRequestId: "req-pending-2")
        let t2 = try XCTUnwrap(store.task(for: id2))
        XCTAssertEqual(TasksPresentation.primaryAction(for: t2, chat: chat), .checkDelivery)
        let route2 = chat.openRoutineTask(t2)
        XCTAssertEqual(route2?.destination, .routineTask(t2.id))

        // A local decision must not strand an unresolved launch behind a hidden row.
        try await store.settle(identity: id2, displayedVersion: 1)
        let pendingSettled = try XCTUnwrap(store.task(for: id2))
        XCTAssertEqual(TasksPresentation.primaryAction(for: pendingSettled, chat: chat), .checkDelivery)
        do {
            try await store.archive(identity: id2)
            XCTFail("Archiving hid pending delivery recovery")
        } catch T3MCPError.toolError {}
        XCTAssertEqual(store.task(for: id2)?.section, .settled)
        XCTAssertEqual(store.pendingLaunch(for: id2)?.clientRequestId, "req-pending-2")

        // 4. Linked task -> Open Thread -> opens linked thread route.
        _ = try await store.recordPendingLaunch(identity: id3, submittedVersion: 1, clientRequestId: "req-link-3")
        _ = try await store.confirmThreadLaunch(
            identity: id3, threadId: "t-linked-1", submittedVersion: 1,
            assumedInitiallyUnsettled: true, clientRequestId: "req-link-3"
        )
        let t3 = try XCTUnwrap(store.task(for: id3))
        XCTAssertEqual(TasksPresentation.primaryAction(for: t3, chat: chat), .openThread("t-linked-1"))
        let route3 = chat.openRoutineTask(t3)
        XCTAssertEqual(route3?.destination, .thread("t-linked-1"))

        // 5. Suggestion manual follow-up stages editable draft in .new without launching a conversation.
        let sugRecord = try XCTUnwrap(store.suggestions(forRoutineId: "r-email", runId: "run-1").first)
        try chat.stageSuggestionFollowUp(sugRecord)
        XCTAssertEqual(chat.chatRoute?.destination, .new)
        let newRoute = try XCTUnwrap(chat.chatRoute)
        XCTAssertTrue(chat.drafts[newRoute]?.contains("thSug") == true)

        // 6. Tab entry refresh, manual refresh, status retry, and local triage (settle/reopen/archive)
        //    must NEVER launch or send a conversation!
        h.controller.selectedTab = .tasks
        await h.controller.refreshForTasksTabEntry()
        await h.controller.refreshWorkspace(silent: false)
        _ = await store.retryLinkedThreadStatus(for: id3)
        XCTAssertEqual(store.task(for: id3)?.linkedThreadDisplayStatus, .needsInput)
        _ = try await store.settle(identity: id1, displayedVersion: 1)
        _ = try await store.reopen(identity: id1)
        _ = try await store.archive(identity: id1)

        XCTAssertFalse(h.host.calls.contains("t3_thread_launch"))
        XCTAssertFalse(h.host.calls.contains("t3_thread_send"))
        XCTAssertFalse(h.host.calls.contains("run_scheduled_task_now"))
    }

    @MainActor
    func testTasksScreenStatesDistinguishDisconnectedCheckingScratchAmbiguousFailedRefreshAndEmpty() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        let conn = h.controller.connection
        let chat = h.controller.chat
        let routines = h.controller.routinesStore
        let store = h.controller.routineTasks

        // 1. Checking before workspace resolves.
        conn.workspaceCheck = .checking
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .checking
        )

        // 2. Scratch workspace (no matching project).
        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "other", "title": "Different"]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": []]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(conn.workspaceCheck, .scratch)
        XCTAssertNil(store.activeScope)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .scratch(workspaceTitle: "Assistant")
        )

        // 3. Ambiguous workspace (duplicate project titles).
        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [
                    ["id": "p1", "title": "Assistant"],
                    ["id": "p2", "title": "assistant"]
                ]]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(conn.workspaceCheck, .ambiguous)
        XCTAssertNil(store.activeScope)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .ambiguousWorkspace(workspaceTitle: "Assistant")
        )

        // 4. Failed refresh with no verified items.
        h.host.scriptedResponder = nil
        h.host.scriptedError = { _, _ in URLError(.notConnectedToInternet) }
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(conn.workspaceCheck, .unavailable)
        if case .failedRefreshNoItems = TasksPresentation.screenState(
            connection: conn, chat: chat, routinesStore: routines, routineTasks: store
        ) {
            // Expected
        } else {
            XCTFail("Expected .failedRefreshNoItems")
        }

        // 5. Verified workspace with zero tasks -> genuinely empty.
        h.host.scriptedError = nil
        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": []]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": []]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertEqual(conn.workspaceCheck, .ready("p"))
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .empty
        )

        // 6. Verified workspace with tasks stays .content even on transient refresh failure.
        try await store.commitHistoryResult(history(1))
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .content
        )
        h.host.scriptedError = { tool, _ in tool == "t3_thread_list" ? URLError(.timedOut) : nil }
        await h.controller.refreshWorkspace(silent: false)
        XCTAssertNotNil(chat.workspaceError)
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .content
        )
        XCTAssertEqual(store.openBadgeCount, 1)

        // 7. Disconnected states (not connected, signed out, no server) hide tasks and badge.
        let oauthServer = T3InstanceConfig(name: "OAuth Primary", baseURLString: "https://oauth.invalid", authMode: .oauth)
        conn.instances.append(oauthServer)
        conn.selectInstance(oauthServer)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .disconnectedNotConnected(serverName: "OAuth Primary")
        )

        conn.oauthClient.markSignedOut(for: oauthServer.id)
        conn.syncAuthState(for: oauthServer.id)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .disconnectedSignedOut(serverName: "OAuth Primary")
        )

        conn.removeInstance(oauthServer)
        conn.removeInstance(h.server)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertEqual(
            TasksPresentation.screenState(connection: conn, chat: chat, routinesStore: routines, routineTasks: store),
            .disconnectedNoServer
        )
    }

    @MainActor
    func testSettingsReturnAndRoutineDetailsDiagnosticsAndLocalization() async throws {
        let h = try makeHarness()
        let store = h.controller.routineTasks
        let now = Date(timeIntervalSince1970: 1_797_940_800)
        h.controller.now = { now }

        // Settings presentation & dismissal preserves Tasks tab.
        h.controller.selectedTab = .tasks
        h.controller.connection.panel = .settings
        XCTAssertEqual(h.controller.selectedTab, .tasks)
        h.controller.connection.panel = nil
        XCTAssertEqual(h.controller.selectedTab, .tasks)

        // Routine details tasks query excludes archived tasks and filters by run ID.
        try await store.commitHistoryResult(history(1))
        let tasksRun1 = store.tasks(forRoutineId: "r-email", runId: "run-1", boundThreadId: "t-bound", now: now)
        XCTAssertEqual(tasksRun1.count, 1)
        XCTAssertFalse(TasksPresentation.shouldShowLastSeen(for: tasksRun1[0], in: store.activeReducerState, now: now))

        // Older tasks can show a timestamp without claiming that the latest check omitted them.
        XCTAssertTrue(TasksPresentation.shouldShowLastSeen(for: tasksRun1[0], in: store.activeReducerState, now: now.addingTimeInterval(172800)))
        XCTAssertFalse(TasksPresentation.omittedFromLatestCheck(tasksRun1[0], in: store.activeReducerState))

        // Omission from a newer complete empty run triggers `shouldShowLastSeen == true`.
        let emptyRun2 = makeObservation(runId: "run-2", ordinal: 2, promptPosition: 4, findings: [])
        try await store.commitHistoryResult(T3RoutineHistoryResult(
            routineId: "r-email", projectId: "p", boundThreadId: "t-bound",
            observations: [emptyRun2], nextCursor: emptyRun2.cursor, latestRunId: emptyRun2.runId
        ))
        let taskAfterOmission = try XCTUnwrap(store.tasks(in: .open, now: now).first)
        XCTAssertTrue(TasksPresentation.shouldShowLastSeen(for: taskAfterOmission, in: store.activeReducerState, now: now))
        XCTAssertTrue(TasksPresentation.omittedFromLatestCheck(taskAfterOmission, in: store.activeReducerState))

        // Diagnostics: prose-only ordinary routine needs no warning; opted-in prose-only, malformed, partial, unavailable warn.
        let proseOutcome = RoutineTaskBindingOutcome(runId: "r1", kind: .proseOnly, recordedAt: now)
        XCTAssertNil(TasksPresentation.outcomeWarning(for: proseOutcome, expectsTasks: false, language: .englishUS))
        XCTAssertNotNil(TasksPresentation.outcomeWarning(for: proseOutcome, expectsTasks: true, language: .englishUS))

        let malformedOutcome = RoutineTaskBindingOutcome(
            runId: "r2", kind: .malformedEnvelope, failureDetail: "malformed_json", recordedAt: now
        )
        XCTAssertNotNil(TasksPresentation.outcomeWarning(for: malformedOutcome, expectsTasks: true, language: .englishUS))

        let partialOutcome = RoutineTaskBindingOutcome(
            runId: "r3", kind: .extracted, coverage: .partial, issues: ["Inbox rate-limited"], recordedAt: now
        )
        let partialWarn = try XCTUnwrap(
            TasksPresentation.outcomeWarning(for: partialOutcome, expectsTasks: true, language: .englishUS)
        )
        XCTAssertEqual(partialWarn.issues, ["Inbox rate-limited"])

        let unavailOutcome = RoutineTaskBindingOutcome(
            runId: "r4", kind: .extracted, coverage: .unavailable, issues: ["Gmail disconnected"], recordedAt: now
        )
        let unavailWarn = try XCTUnwrap(
            TasksPresentation.outcomeWarning(for: unavailOutcome, expectsTasks: true, language: .estonian)
        )
        XCTAssertEqual(unavailWarn.issues, ["Gmail disconnected"])

        // Verify English and Estonian localizations resolve distinctly for core task strings.
        let keysToCheck: [String.LocalizationValue] = [
            "Tasks",
            "Open",
            "In Thread",
            "Handle in New Thread",
            "Continue Draft",
            "Check Delivery",
            "Open Routine Thread in Chat",
            "Open Routines",
            "Tasks from latest run",
            "Archive Task?",
            "Task decisions and links to conversations stay on this device."
        ]
        for key in keysToCheck {
            let en = L10n.string(key, language: .englishUS)
            let et = L10n.string(key, language: .estonian)
            XCTAssertFalse(en.isEmpty)
            XCTAssertFalse(et.isEmpty)
            XCTAssertNotEqual(en, et, "Expected distinct Estonian localization for \(en)")
        }
    }

    // MARK: - End-to-End Friday-to-Wednesday Scenario & Device-Local Boundary

    @MainActor
    private final class SimulatedStandardT3Workspace {
        struct QueuedRun {
            let runId: String
            let status: String
            let assistantText: String?
            let startedAt: String
            let completedAt: String?
        }

        let projectId = "p-test"
        let projectTitle = "Assistant"
        let routineId = "r-important-email"
        let boundThreadId = "t-routine-email"

        var createdRoutine: TaskJSON?
        var createdPrompt: String?
        var queuedRuns: [QueuedRun] = []
        var runs: [TaskJSON] = []
        var routineItems: [TaskJSON] = []
        var latestRoutineRunId: String?
        var latestRoutineUpdatedAt = "2026-12-21T07:00:00Z"
        var launchedThreads: [String: TaskJSON] = [:]
        var launchedByRequestId: [String: String] = [:]
        private var nextPosition = 1
        private var nextLaunchNumber = 1

        func install(on host: TaskHistoryHost) {
            host.scriptedError = nil
            host.scriptedResponder = { [weak self] tool, args in
                guard let self else { return nil }
                return self.handle(tool: tool, args: args)
            }
        }

        @discardableResult
        func recordRun(_ run: QueuedRun, manual: Bool = true) -> Int {
            let ordinal = runs.count + 1
            var runMeta: TaskJSON = [
                "runId": run.runId,
                "ordinal": ordinal,
                "status": run.status,
                "startedAt": run.startedAt
            ]
            if let completedAt = run.completedAt {
                runMeta["completedAt"] = completedAt
            }
            runs.append(runMeta)

            let trigger = manual ? "manual" : "scheduled"
            let promptPos = nextPosition
            nextPosition += 1
            routineItems.append([
                "itemId": "u-\(run.runId)",
                "position": promptPos,
                "type": "user_message",
                "sourceThreadId": boundThreadId,
                "visibility": "local",
                "status": "completed",
                "runId": run.runId,
                "messageId": "scheduled-task-message:\(routineId):\(ordinal):\(trigger)"
            ])
            if let assistantText = run.assistantText {
                let assistantPos = nextPosition
                nextPosition += 1
                routineItems.append([
                    "itemId": "a-\(run.runId)",
                    "position": assistantPos,
                    "type": "assistant_message",
                    "sourceThreadId": boundThreadId,
                    "visibility": "local",
                    "status": "completed",
                    "runId": run.runId,
                    "text": assistantText
                ])
            }
            latestRoutineRunId = run.runId
            latestRoutineUpdatedAt = run.completedAt ?? run.startedAt
            if var row = createdRoutine {
                row["lastRunStatus"] = run.status == "completed" ? "succeeded" : run.status
                createdRoutine = row
            }
            return ordinal
        }

        private func handle(tool: String, args: TaskJSON) -> TaskJSON {
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": [
                    "projects": [["id": projectId, "title": projectTitle]]
                ]]]
            case "schedule_task":
                let title = args["title"] as? String ?? "Important Email"
                let prompt = args["prompt"] as? String
                let enabled = args["enabled"] as? Bool ?? false
                let schedule = args["schedule"] as? TaskJSON ?? ["type": "fixed_time", "timeOfDay": "07:30"]
                if let prompt { createdPrompt = prompt }
                createdRoutine = [
                    "scheduledTaskId": routineId,
                    "title": title,
                    "enabled": enabled,
                    "schedule": schedule,
                    "projectId": projectId,
                    "boundThreadId": boundThreadId,
                    "lastRunStatus": runs.last.flatMap { ($0["status"] as? String) == "completed" ? "succeeded" : ($0["status"] as? String) } ?? "never"
                ]
                return ["result": ["structuredContent": ["scheduledTaskId": routineId]]]
            case "list_scheduled_tasks":
                guard let row = createdRoutine else {
                    return ["result": ["structuredContent": ["tasks": []]]]
                }
                if let requestedId = args["scheduledTaskId"] as? String {
                    guard requestedId == routineId else {
                        return ["result": ["structuredContent": ["tasks": []]]]
                    }
                    var detail = row
                    if let createdPrompt { detail["prompt"] = createdPrompt }
                    return ["result": ["structuredContent": ["tasks": [detail]]]]
                }
                return ["result": ["structuredContent": ["tasks": [row]]]]
            case "run_scheduled_task_now":
                let taskId = args["taskId"] as? String ?? ""
                guard taskId == routineId else {
                    return ["result": ["structuredContent": ["taskId": taskId]]]
                }
                if !queuedRuns.isEmpty {
                    let next = queuedRuns.removeFirst()
                    recordRun(next, manual: true)
                }
                return ["result": ["structuredContent": [
                    "taskId": routineId,
                    "threadId": boundThreadId
                ]]]
            case "t3_thread_list":
                if let reqId = args["clientRequestId"] as? String {
                    let matches = launchedByRequestId[reqId].flatMap { launchedThreads[$0] }.map { [$0] } ?? []
                    return ["result": ["structuredContent": ["threads": matches]]]
                }
                var threads: [TaskJSON] = []
                if createdRoutine != nil {
                    var bound: TaskJSON = [
                        "threadId": boundThreadId,
                        "projectId": projectId,
                        "title": "Important Email",
                        "status": runs.last?["status"] as? String ?? "completed",
                        "updatedAt": latestRoutineUpdatedAt,
                        "settled": false,
                        "archived": false
                    ]
                    if let latestRoutineRunId { bound["latestRunId"] = latestRoutineRunId }
                    threads.append(bound)
                }
                threads.append(contentsOf: launchedThreads.values.sorted {
                    ($0["threadId"] as? String ?? "") < ($1["threadId"] as? String ?? "")
                })
                return ["result": ["structuredContent": ["threads": threads]]]
            case "t3_thread_read":
                let threadId = args["threadId"] as? String ?? ""
                if threadId == boundThreadId {
                    return ["result": ["structuredContent": [
                        "thread": [
                            "threadId": boundThreadId,
                            "projectId": projectId,
                            "title": "Important Email",
                            "status": runs.last?["status"] as? String ?? "completed",
                            "updatedAt": latestRoutineUpdatedAt
                        ],
                        "view": "messages",
                        "recentRuns": runs,
                        "items": routineItems
                    ]]]
                }
                if let thread = launchedThreads[threadId] {
                    return ["result": ["structuredContent": [
                        "thread": thread,
                        "view": "messages",
                        "items": []
                    ]]]
                }
                return ["result": ["structuredContent": [:]]]
            case "t3_thread_launch":
                let threadId = "t-booking-reply-\(nextLaunchNumber)"
                nextLaunchNumber += 1
                let title = args["title"] as? String ?? "Task"
                let reqId = args["clientRequestId"] as? String
                let thread: TaskJSON = [
                    "threadId": threadId,
                    "projectId": projectId,
                    "title": title,
                    "status": "completed",
                    "settled": false,
                    "archived": false,
                    "updatedAt": "2026-12-21T08:00:00Z"
                ]
                launchedThreads[threadId] = thread
                if let reqId { launchedByRequestId[reqId] = threadId }
                return ["result": ["structuredContent": [
                    "threadId": threadId,
                    "projectId": projectId,
                    "title": title,
                    "status": "starting",
                    "runId": "launch-run-\(nextLaunchNumber)",
                    "settled": false,
                    "archived": false
                ]]]
            case "t3_thread_organize":
                let threadId = args["threadId"] as? String ?? ""
                let action = args["action"] as? String ?? ""
                guard var thread = launchedThreads[threadId] else {
                    return ["result": ["structuredContent": [:]]]
                }
                switch action {
                case "settle":
                    thread["settled"] = true
                    thread["settledAt"] = "2026-12-21T08:05:00Z"
                    thread["updatedAt"] = "2026-12-21T08:05:00Z"
                case "unsettle":
                    thread["settled"] = false
                    thread.removeValue(forKey: "settledAt")
                    thread["updatedAt"] = "2026-12-21T08:06:00Z"
                case "archive":
                    thread["archived"] = true
                    thread["updatedAt"] = "2026-12-21T08:07:00Z"
                default:
                    break
                }
                launchedThreads[threadId] = thread
                return ["result": ["structuredContent": ["thread": thread]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }
    }

    private func routineReport(
        prose: String,
        coverage: String = "complete",
        issues: [String] = [],
        tasksJSON: String
    ) -> String {
        let issuesJSON = issues.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        \(prose)

        ```vela-tasks
        {
          "version": 1,
          "coverage": "\(coverage)",
          "issues": [\(issuesJSON)],
          "tasks": [\(tasksJSON)]
        }
        ```
        """
    }

    @MainActor
    func testCustomRoutineImportsMultipleSourcesAndKeepsOneTaskPerSourceAndKey() async throws {
        let h = try makeHarness(verifyWorkspace: false)
        let workspace = SimulatedStandardT3Workspace()
        workspace.install(on: h.host)
        let routines = h.controller.routinesStore
        var draft = RoutineEditorDraft(existing: nil)
        draft.title = "Seisukontroll"
        draft.prompt = "Kontrolli ida- ja lääneosakonna varukoopiaid."
        draft.createActionableTasks = true
        let saved = try await routines.saveRoutineDraft(draft)
        let routine = try XCTUnwrap(saved)
        let details = try await routines.routineDetails(routine)
        let reopened = RoutineEditorDraft(existing: details)
        XCTAssertTrue(reopened.createActionableTasks)
        XCTAssertEqual(reopened.prompt, draft.prompt)
        XCTAssertFalse(reopened.hasChanges)

        let report = routineReport(prose: "Varundamine nurjus mitmes asukohas.", tasksJSON: """
            {"source":"backup_monitor","key":"east:backup_failed","title":"Kontrolli idaosakonna varukoopiat","summary":"Varundamine nurjus."},
            {"source":"backup_monitor","key":"west:backup_failed","title":"Kontrolli lääneosakonna varukoopiat","summary":"Varundamine nurjus."},
            {"source":"remote_storage","key":"east:backup_failed","title":"Kontrolli kaugvarundust","sourceURL":"https://storage.example/backups"}
            """)
        for day in [21, 22] {
            workspace.queuedRuns.append(.init(
                runId: "check-\(day)", status: "completed", assistantText: report,
                startedAt: "2026-12-\(day)T06:00:00Z", completedAt: "2026-12-\(day)T06:01:00Z"
            ))
            await routines.runRoutineNow(routine)
            await h.controller.refreshWorkspace(silent: false)
            let store = h.controller.routineTasks
            XCTAssertEqual(store.openBadgeCount, 3)
            let tasks = store.tasks(in: .open)
            XCTAssertEqual(Set(tasks.map { $0.identity.obligationKey.rawValue }), ["east:backup_failed", "west:backup_failed"])
            XCTAssertEqual(Set(tasks.map { $0.identity.source.rawValue }), ["backup_monitor", "remote_storage"])
            for task in tasks {
                XCTAssertEqual(task.version, 1)
                let prompt = try XCTUnwrap(task.draftPrompt(language: .estonian))
                XCTAssertTrue(prompt.contains(task.identity.obligationKey.rawValue))
                XCTAssertTrue(prompt.contains(task.identity.source.rawValue))
            }
        }
    }

    @MainActor
    func testFridayToWednesdayBookingEndToEndWorkflowWithStandardT3Host() async throws {
        // Clean simulated test workspace (unverified before first refresh).
        let h = try makeHarness(verifyWorkspace: false)
        let workspace = SimulatedStandardT3Workspace()
        workspace.install(on: h.host)
        let controller = h.controller
        let store = controller.routineTasks
        let chat = controller.chat
        let routines = controller.routinesStore

        // 1. Create Action Review paused via real template + editor draft path.
        let template = try XCTUnwrap(RoutineTemplate.presets(language: .englishUS).first { $0.kind == .actionReview })
        XCTAssertTrue(template.createsActionableTasks)
        var editorDraft = RoutineEditorDraft(existing: nil)
        editorDraft.applyTemplate(template)
        let savedRoutine = try await routines.saveRoutineDraft(editorDraft)
        let created = try XCTUnwrap(savedRoutine)
        XCTAssertEqual(created.id, workspace.routineId)
        XCTAssertEqual(created.enabledState, false)

        let scheduleCall = try XCTUnwrap(h.host.recordedCalls.last { $0.tool == "schedule_task" })
        XCTAssertEqual(scheduleCall.args["enabled"] as? Bool, false)
        XCTAssertEqual(scheduleCall.args["freshSession"] as? Bool, true)
        XCTAssertEqual(scheduleCall.args["bindToCurrentThread"] as? Bool, false)
        let savedPrompt = try XCTUnwrap(scheduleCall.args["prompt"] as? String)
        XCTAssertTrue(RoutineTaskPromptContract.hasContract(savedPrompt))
        XCTAssertTrue(savedPrompt.contains("Leave all sources unchanged."))
        XCTAssertFalse(savedPrompt.contains("Gmail"))

        // 2. Run once for Friday booking, sync via controller, verify source & clean preview.
        let fridayProse = "Alex asked you to confirm the studio booking by Friday at 17:00."
        let fridayReport = routineReport(
            prose: fridayProse,
            tasksJSON: """
            {
              "source": "gmail",
              "threadId": "11111111111111d1",
              "key": "11111111111111d2:confirm_booking",
              "title": "Confirm the booking with Alex",
              "summary": "Reply by Friday at 17:00.",
              "dueAt": "2026-12-25T17:00:00+02:00",
              "revision": "11111111111111d2",
              "sourceURL": "https://mail.google.com/mail/u/0/#inbox/11111111111111d1",
              "action": "draft_reply"
            }
            """
        )
        workspace.queuedRuns.append(.init(
            runId: "run-friday",
            status: "completed",
            assistantText: fridayReport,
            startedAt: "2026-12-21T07:30:00Z",
            completedAt: "2026-12-21T07:31:00Z"
        ))
        await routines.runRoutineNow(created)
        XCTAssertEqual(routines.routines.first?.enabledState, false, "Run Now must keep routine paused")

        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(store.openBadgeCount, 1)
        let fridayTask = try XCTUnwrap(store.tasks(in: .open).first)
        XCTAssertEqual(fridayTask.dueAt, try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-25T17:00:00+02:00")))
        XCTAssertEqual(fridayTask.identity.source.rawValue, "gmail")
        XCTAssertEqual(fridayTask.sourceURL?.host, "mail.google.com")
        XCTAssertEqual(fridayTask.sourceURL?.scheme, "https")
        XCTAssertEqual(RoutineTaskExtractor.displayText(from: fridayReport), fridayProse)
        XCTAssertEqual(FeedPreview.text(fridayReport), fridayProse)
        XCTAssertEqual(SpeechTextCleaner.cleanForSpeech(fridayReport), fridayProse)

        // 3. Open editable draft — before Send there must be no placeholder thread or model turn.
        let draftRoute = try XCTUnwrap(chat.openRoutineTask(fridayTask))
        XCTAssertEqual(draftRoute.destination, .routineTask(fridayTask.id))
        let initialSeed = try XCTUnwrap(chat.drafts[draftRoute])
        XCTAssertTrue(initialSeed.contains("11111111111111d1"))
        XCTAssertTrue(initialSeed.contains("Do not send or change anything."))
        let editedPrompt = initialSeed + " Mention afternoon availability."
        chat.drafts[draftRoute] = editedPrompt
        XCTAssertEqual(h.host.allCalls.filter { $0 == "t3_thread_launch" || $0 == "t3_thread_send" }.count, 0)

        // 4. Send prompt once and settle resulting conversation (Gmail left unchanged).
        chat.submit(try XCTUnwrap(chat.drafts[draftRoute]), to: draftRoute)
        try await waitUntil { chat.pending[draftRoute] == nil && store.task(for: fridayTask.identity)?.linkedThreadId != nil }
        XCTAssertEqual(h.host.allCalls.filter { $0 == "t3_thread_launch" }.count, 1)
        let launchCall = try XCTUnwrap(h.host.recordedCalls.last { $0.tool == "t3_thread_launch" })
        XCTAssertEqual(launchCall.args["generateTitle"] as? Bool, false)
        XCTAssertEqual(launchCall.args["message"] as? String, editedPrompt)
        XCTAssertEqual(launchCall.args["title"] as? String, fridayTask.title)
        XCTAssertEqual(launchCall.args["projectId"] as? String, workspace.projectId)

        let linkedTask = try XCTUnwrap(store.task(for: fridayTask.identity))
        let linkedThreadId = try XCTUnwrap(linkedTask.linkedThreadId)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertEqual(store.tasks(in: .inThread).map(\.identity), [fridayTask.identity])

        let settleOrg = await chat.organizeThread(linkedThreadId, action: .settle)
        XCTAssertTrue(settleOrg.isConfirmed)
        XCTAssertEqual(store.openBadgeCount, 0)
        XCTAssertTrue(store.tasks(in: .inThread).isEmpty)
        XCTAssertEqual(store.tasks(in: .settled).map(\.identity), [fridayTask.identity])

        // 5. Move same booking deadline to Wednesday and run check again.
        let wednesdayReport = routineReport(
            prose: "Alex moved the booking deadline to Wednesday at 17:00.",
            tasksJSON: """
            {
              "source": "gmail",
              "threadId": "11111111111111d1",
              "key": "11111111111111d2:confirm_booking",
              "title": "Confirm the booking with Alex",
              "summary": "Deadline moved from Friday to Wednesday at 17:00.",
              "dueAt": "2026-12-23T17:00:00+02:00",
              "revision": "222222221122",
              "sourceURL": "https://mail.google.com/mail/u/0/#inbox/11111111111111d1",
              "action": "draft_reply"
            }
            """
        )
        workspace.queuedRuns.append(.init(
            runId: "run-wednesday",
            status: "completed",
            assistantText: wednesdayReport,
            startedAt: "2026-12-22T07:30:00Z",
            completedAt: "2026-12-22T07:31:00Z"
        ))
        await routines.runRoutineNow(try XCTUnwrap(routines.routines.first))
        await controller.refreshWorkspace(silent: false)

        // Exactly one Updated task returns to Open with original thread link and badge 1.
        XCTAssertEqual(store.openBadgeCount, 1)
        XCTAssertEqual(store.tasks(in: .open).count, 1)
        let updatedBooking = try XCTUnwrap(store.tasks(in: .open).first)
        XCTAssertEqual(updatedBooking.dueAt, try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-23T17:00:00+02:00")))
        XCTAssertEqual(updatedBooking.identity, fridayTask.identity)
        XCTAssertTrue(updatedBooking.isUpdated)
        XCTAssertEqual(updatedBooking.version, 2)
        XCTAssertNil(updatedBooking.handledVersion)
        XCTAssertEqual(updatedBooking.linkedThreadId, linkedThreadId)
        XCTAssertEqual(TasksPresentation.primaryAction(for: updatedBooking, chat: chat), .openThread(linkedThreadId))

        // Repeated refreshes do not hide the update or create another launch.
        await controller.refreshWorkspace(silent: false)
        await controller.refreshForTasksTabEntry()
        await controller.refreshWorkspace(silent: true)
        XCTAssertEqual(store.openBadgeCount, 1)
        XCTAssertTrue(store.task(for: fridayTask.identity)?.isUpdated == true)
        XCTAssertEqual(h.host.allCalls.filter { $0 == "t3_thread_launch" }.count, 1)
        XCTAssertEqual(h.host.allCalls.filter { $0 == "t3_thread_send" }.count, 0)

        // Opening the link revisits the same conversation with zero extra launches.
        let revisitRoute = try XCTUnwrap(chat.openRoutineTask(updatedBooking))
        XCTAssertEqual(revisitRoute.destination, .thread(linkedThreadId))
        XCTAssertEqual(chat.chatRoute, revisitRoute)
        XCTAssertEqual(h.host.allCalls.filter { $0 == "t3_thread_launch" }.count, 1)

        // 6. Exercise omitted item, empty check, missed runs (partial + unavailable), malformed output & failed latest run.
        // Run 3: Omitted booking (complete check mentioning only a second item).
        workspace.recordRun(.init(
            runId: "run-omitted",
            status: "completed",
            assistantText: routineReport(
                prose: "Invoice reminder arrived.",
                tasksJSON: """
                {
                  "source": "gmail",
                  "threadId": "11111111111111f9",
                  "key": "11111111111111fa:review_invoice",
                  "title": "Review studio invoice",
                  "summary": "Verify VAT number.",
                  "dueAt": "2026-12-28",
                  "revision": "11111111111111fa",
                  "action": "review"
                }
                """
            ),
            startedAt: "2026-12-22T09:00:00Z",
            completedAt: "2026-12-22T09:01:00Z"
        ), manual: false)
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(store.openBadgeCount, 2)
        let bookingAfterOmission = try XCTUnwrap(store.task(for: fridayTask.identity))
        XCTAssertTrue(TasksPresentation.omittedFromLatestCheck(bookingAfterOmission, in: store.activeReducerState))
        XCTAssertTrue(TasksPresentation.shouldShowLastSeen(for: bookingAfterOmission, in: store.activeReducerState))
        let invoiceTask = try XCTUnwrap(store.tasks(in: .open).first { $0.identity != fridayTask.identity })

        // Run 4: Empty check (complete, tasks: []).
        workspace.recordRun(.init(
            runId: "run-empty",
            status: "completed",
            assistantText: routineReport(prose: "No new actionable messages.", tasksJSON: ""),
            startedAt: "2026-12-22T10:00:00Z",
            completedAt: "2026-12-22T10:01:00Z"
        ), manual: false)
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(store.openBadgeCount, 2)

        // Runs 5 & 6 (missed runs imported together oldest-first): partial Gmail, then unavailable Gmail.
        workspace.recordRun(.init(
            runId: "run-partial",
            status: "completed",
            assistantText: routineReport(
                prose: "Checked primary inbox only.",
                coverage: "partial",
                issues: ["Label query timed out"],
                tasksJSON: ""
            ),
            startedAt: "2026-12-22T11:00:00Z",
            completedAt: "2026-12-22T11:01:00Z"
        ), manual: false)
        workspace.recordRun(.init(
            runId: "run-unavailable",
            status: "completed",
            assistantText: routineReport(
                prose: "Gmail could not be reached.",
                coverage: "unavailable",
                issues: ["Gmail connector disconnected"],
                tasksJSON: ""
            ),
            startedAt: "2026-12-22T12:00:00Z",
            completedAt: "2026-12-22T12:01:00Z"
        ), manual: false)
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(store.openBadgeCount, 2)
        XCTAssertEqual(store.outcome(for: workspace.routineId, boundThreadId: workspace.boundThreadId)?.coverage, .unavailable)
        XCTAssertNotNil(TasksPresentation.workspaceCoverageNotice(
            routineTasks: store, routines: routines.routines, language: .englishUS
        ))

        // Runs 7 & 8 (missed runs): malformed output, then failed latest run.
        workspace.recordRun(.init(
            runId: "run-malformed",
            status: "completed",
            assistantText: "Briefing prose.\n\n```vela-tasks\n{ \"version\": 1, \"coverage\": ",
            startedAt: "2026-12-22T13:00:00Z",
            completedAt: "2026-12-22T13:01:00Z"
        ), manual: false)
        workspace.recordRun(.init(
            runId: "run-failed",
            status: "failed",
            assistantText: nil,
            startedAt: "2026-12-22T14:00:00Z",
            completedAt: "2026-12-22T14:00:20Z"
        ), manual: false)
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(store.openBadgeCount, 2, "No outstanding task may disappear after malformed or failed runs")
        let failedOutcome = try XCTUnwrap(store.outcome(for: workspace.routineId, boundThreadId: workspace.boundThreadId))
        XCTAssertEqual(failedOutcome.kind, .failed)
        XCTAssertNotNil(TasksPresentation.outcomeWarning(for: failedOutcome, expectsTasks: true, language: .englishUS))

        let key = RoutineTaskBindingKey(routineId: workspace.routineId, boundThreadId: workspace.boundThreadId)
        let watermark = try XCTUnwrap(store.activeReducerState?.bindingWatermarks[key])
        XCTAssertEqual(watermark.processedRunIds, [
            "run-friday", "run-wednesday", "run-omitted", "run-empty",
            "run-partial", "run-unavailable", "run-malformed", "run-failed"
        ])
        XCTAssertEqual(Set(store.tasks(in: .open).map(\.identity)), [fridayTask.identity, invoiceTask.identity])
        XCTAssertEqual(h.host.allCalls.filter { $0 == "run_scheduled_task_now" }.count, 2)

        // 7. Restart after each local decision and verify it independently of the host.
        func restoredStore() -> RoutineTaskStore {
            let app = h.reinstantiate()
            app.connection.assistantProjectId = workspace.projectId
            return app.routineTasks
        }
        let callsBeforeLocalTriage = h.host.allCalls.count
        _ = try await store.settle(identity: fridayTask.identity, displayedVersion: updatedBooking.version)
        let afterSettle = restoredStore()
        XCTAssertEqual(afterSettle.task(for: fridayTask.identity)?.triageState, .settled)
        _ = try await afterSettle.reopen(identity: fridayTask.identity)
        let afterReopen = restoredStore()
        XCTAssertEqual(afterReopen.task(for: fridayTask.identity)?.triageState, .open)
        _ = try await afterReopen.archive(identity: invoiceTask.identity)

        let relaunched = h.reinstantiate()
        relaunched.connection.assistantProjectId = workspace.projectId
        XCTAssertEqual(relaunched.routineTasks.openBadgeCount, 1)
        let persistedBooking = try XCTUnwrap(relaunched.routineTasks.task(for: fridayTask.identity))
        XCTAssertEqual(persistedBooking.triageState, .open)
        XCTAssertEqual(persistedBooking.linkedThreadId, linkedThreadId)
        XCTAssertEqual(relaunched.routineTasks.task(for: invoiceTask.identity)?.triageState, .archived)

        XCTAssertEqual(h.host.allCalls.count, callsBeforeLocalTriage)
        // The simulated host should receive only the standard T3 calls used in this workflow.
        let allowedStandardTools: Set<String> = [
            "t3_project_list", "t3_thread_list", "t3_thread_read", "t3_thread_launch",
            "t3_thread_organize", "list_scheduled_tasks", "schedule_task", "run_scheduled_task_now",
            "orchestrator_capabilities"
        ]
        XCTAssertTrue(Set(h.host.allCalls).isSubset(of: allowedStandardTools))
    }

    @MainActor
    func testIndependentIPhoneAndIPadInstallationsShareT3ConversationsWithLocalTriageAndLinksAndOfflineReset() async throws {
        // Two independent installations (iPhone and iPad) pointing to one shared T3 host.
        let sharedDomain = UUID().uuidString.lowercased() + ".invalid"
        let iphone = try makeHarness(origin: sharedDomain, token: "token-iphone", verifyWorkspace: false)
        let sharedHost = iphone.host
        let workspace = SimulatedStandardT3Workspace()
        workspace.install(on: sharedHost)

        let ipad = try makeHarness(
            origin: sharedDomain, token: "token-ipad", verifyWorkspace: false, sharedHost: sharedHost
        )
        let ipadController = ipad.controller

        // Host has a paused Important Email routine with Friday booking report.
        workspace.createdPrompt = RoutineTaskPromptContract.decorate(
            "Check Gmail for bookings.", enabled: true
        )
        workspace.createdRoutine = [
            "scheduledTaskId": workspace.routineId,
            "title": "Important Email",
            "enabled": false,
            "schedule": ["type": "fixed_time", "timeOfDay": "07:30"],
            "projectId": workspace.projectId,
            "boundThreadId": workspace.boundThreadId,
            "lastRunStatus": "succeeded"
        ]
        workspace.recordRun(.init(
            runId: "run-friday",
            status: "completed",
            assistantText: routineReport(
                prose: "Confirm Friday booking with Alex.",
                tasksJSON: """
                {
                  "source": "gmail",
                  "threadId": "11111111111111d1",
                  "key": "11111111111111d2:confirm_booking",
                  "title": "Confirm the booking with Alex",
                  "dueAt": "2026-12-25T17:00:00+02:00",
                  "revision": "11111111111111d2",
                  "action": "draft_reply"
                }
                """
            ),
            startedAt: "2026-12-21T07:30:00Z",
            completedAt: "2026-12-21T07:31:00Z"
        ))

        // Both devices sync the same shared host and see 1 Open task (same obligation, distinct local scopes).
        await iphone.controller.refreshWorkspace(silent: false)
        await ipadController.refreshWorkspace(silent: false)
        XCTAssertEqual(iphone.controller.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(ipadController.routineTasks.openBadgeCount, 1)
        let bookingId = try XCTUnwrap(iphone.controller.routineTasks.tasks(in: .open).first?.identity)
        let ipadBookingId = try XCTUnwrap(ipadController.routineTasks.tasks(in: .open).first?.identity)
        XCTAssertEqual(bookingId.threadId, ipadBookingId.threadId)
        XCTAssertEqual(bookingId.obligationKey, ipadBookingId.obligationKey)
        XCTAssertNotEqual(bookingId.scope, ipadBookingId.scope)

        // iPhone launches a thread with interrupted delivery (host accepts launch, transport times out).
        let baseResponder = sharedHost.scriptedResponder
        var failOnce = true
        sharedHost.scriptedError = { tool, args in
            if tool == "t3_thread_launch", failOnce {
                failOnce = false
                // Simulate host accepting launch before the connection drops.
                _ = baseResponder?(tool, args)
                return URLError(.timedOut)
            }
            return nil
        }

        let iphoneTask = try XCTUnwrap(iphone.controller.routineTasks.task(for: bookingId))
        let iphoneDraftRoute = try XCTUnwrap(iphone.controller.chat.openRoutineTask(iphoneTask))
        iphone.controller.chat.submit(try XCTUnwrap(iphone.controller.chat.drafts[iphoneDraftRoute]), to: iphoneDraftRoute)
        try await waitUntil { iphone.controller.chat.pending[iphoneDraftRoute]?.error != nil }
        XCTAssertEqual(sharedHost.allCalls.filter { $0 == "t3_thread_launch" }.count, 1)
        XCTAssertNotNil(iphone.controller.routineTasks.pendingLaunch(for: bookingId))

        // Relaunch iPhone and recover delivery without a second launch.
        sharedHost.scriptedError = nil
        let iphoneRecovered = iphone.reinstantiate()
        await iphoneRecovered.refreshWorkspace(silent: false)
        let recoveryRoute = ChatRoute(serverID: iphone.server.id, destination: .routineTask(iphoneTask.id))
        await iphoneRecovered.chat.checkPendingTaskLaunch(for: recoveryRoute)
        XCTAssertEqual(sharedHost.allCalls.filter { $0 == "t3_thread_launch" }.count, 1)
        let sharedThreadId = try XCTUnwrap(iphoneRecovered.routineTasks.task(for: bookingId)?.linkedThreadId)
        XCTAssertEqual(iphoneRecovered.routineTasks.tasks(in: .inThread).map(\.identity), [bookingId])

        // iPhone settles the shared T3 conversation.
        let settledOrg = await iphoneRecovered.chat.organizeThread(sharedThreadId, action: .settle)
        XCTAssertTrue(settledOrg.isConfirmed)
        XCTAssertEqual(iphoneRecovered.routineTasks.openBadgeCount, 0)
        XCTAssertEqual(iphoneRecovered.routineTasks.tasks(in: .settled).map(\.identity), [bookingId])

        // iPad refreshes against the SAME host: T3 conversation is shared, but triage and task link stay local!
        await ipadController.refreshWorkspace(silent: false)
        XCTAssertTrue(ipadController.chat.assistantThreads.contains { $0.id == sharedThreadId },
                      "Shared T3 conversation must appear in iPad Chat")
        let ipadTask = try XCTUnwrap(ipadController.routineTasks.task(for: ipadBookingId))
        XCTAssertEqual(ipadController.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(ipadTask.triageState, .open)
        XCTAssertNil(ipadTask.linkedThreadId, "iPad must not infer iPhone's local task-to-thread link")

        // iPad archives the task locally; Wednesday deadline arrives on the shared host.
        _ = try await ipadController.routineTasks.archive(identity: ipadBookingId)
        XCTAssertEqual(ipadController.routineTasks.openBadgeCount, 0)

        workspace.recordRun(.init(
            runId: "run-wednesday",
            status: "completed",
            assistantText: routineReport(
                prose: "Deadline moved to Wednesday at 17:00.",
                tasksJSON: """
                {
                  "source": "gmail",
                  "threadId": "11111111111111d1",
                  "key": "11111111111111d2:confirm_booking",
                  "title": "Confirm the booking with Alex",
                  "dueAt": "2026-12-23T17:00:00+02:00",
                  "revision": "222222221122",
                  "action": "draft_reply"
                }
                """
            ),
            startedAt: "2026-12-22T07:30:00Z",
            completedAt: "2026-12-22T07:31:00Z"
        ))

        await iphoneRecovered.refreshWorkspace(silent: false)
        await ipadController.refreshWorkspace(silent: false)
        // iPhone reopens Updated with original link; iPad remains muted locally.
        XCTAssertEqual(iphoneRecovered.routineTasks.openBadgeCount, 1)
        XCTAssertEqual(iphoneRecovered.routineTasks.task(for: bookingId)?.linkedThreadId, sharedThreadId)
        XCTAssertEqual(iphoneRecovered.routineTasks.task(for: bookingId)?.isUpdated, true)
        XCTAssertEqual(ipadController.routineTasks.openBadgeCount, 0)
        XCTAssertEqual(ipadController.routineTasks.task(for: ipadBookingId)?.triageState, .archived)
        XCTAssertNil(ipadController.routineTasks.task(for: ipadBookingId)?.linkedThreadId)

        // Offline reset on iPhone deletes local task file without affecting iPad or shared host.
        let callsBeforeReset = sharedHost.allCalls.count
        sharedHost.scriptedError = { _, _ in URLError(.notConnectedToInternet) }
        iphoneRecovered.resetLocalState()
        await iphoneRecovered.waitForPendingReset()
        XCTAssertEqual(sharedHost.allCalls.count, callsBeforeReset)
        XCTAssertNotNil(workspace.launchedThreads[sharedThreadId])
        XCTAssertFalse(FileManager.default.fileExists(atPath: iphone.fileURL.path))
        XCTAssertTrue(iphoneRecovered.connection.instances.isEmpty)
        XCTAssertEqual(iphoneRecovered.routineTasks.openBadgeCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ipad.fileURL.path))
        XCTAssertEqual(ipadController.routineTasks.task(for: ipadBookingId)?.triageState, .archived)
    }

    @MainActor
    func testEnglishAndEstonianLocalizationAndSpokenPreviewsForRoutineTasks() throws {
        // Templates and local draft seeds in English and Estonian.
        let enTemplate = try XCTUnwrap(RoutineTemplate.presets(language: .englishUS).first { $0.kind == .actionReview })
        let etTemplate = try XCTUnwrap(RoutineTemplate.presets(language: .estonian).first { $0.kind == .actionReview })
        XCTAssertNotEqual(enTemplate.title, etTemplate.title)
        XCTAssertNotEqual(enTemplate.prompt, etTemplate.prompt)

        let enDraft = try XCTUnwrap(RoutineTaskAction.draftReply.draftPrompt(threadId: "11111111111111d1", language: .englishUS))
        let etDraft = try XCTUnwrap(RoutineTaskAction.draftReply.draftPrompt(threadId: "11111111111111d1", language: .estonian))
        let enReview = try XCTUnwrap(RoutineTaskAction.review.draftPrompt(threadId: "11111111111111d1", language: .englishUS))
        let etReview = try XCTUnwrap(RoutineTaskAction.review.draftPrompt(threadId: "11111111111111d1", language: .estonian))
        XCTAssertTrue(enDraft.contains("11111111111111d1") && etDraft.contains("11111111111111d1"))
        XCTAssertNotEqual(enDraft, etDraft)
        XCTAssertNotEqual(enReview, etReview)

        // Deadline formatting in English and Estonian for both timestamp and date-only due values.
        let timedDue = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-23T17:00:00+02:00"))
        let dateOnlyDue = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-23"))
        XCTAssertFalse(DateDisplay.taskDueDate(timedDue, language: .englishUS).isEmpty)
        XCTAssertFalse(DateDisplay.taskDueDate(timedDue, language: .estonian).isEmpty)
        XCTAssertFalse(DateDisplay.taskDueDate(dateOnlyDue, language: .englishUS).isEmpty)
        XCTAssertFalse(DateDisplay.taskDueDate(dateOnlyDue, language: .estonian).isEmpty)

        // Spoken previews and feed previews strip valid and unclosed vela-tasks blocks in both languages.
        let enReport = routineReport(
            prose: "Alex moved the booking deadline to Wednesday at 17:00.",
            tasksJSON: #"{"source":"gmail","threadId":"11111111111111d1","key":"m1:booking","title":"Confirm"}"#
        )
        let etReport = "Alex tõstis broneeringu tähtaja kolmapäeval kell 17:00.\n\n```vela-tasks\n{\"version\":1,\"coverage\":\"complete\""
        for (raw, expected) in [
            (enReport, "Alex moved the booking deadline to Wednesday at 17:00."),
            (etReport, "Alex tõstis broneeringu tähtaja kolmapäeval kell 17:00.")
        ] {
            XCTAssertEqual(RoutineTaskExtractor.displayText(from: raw), expected)
            XCTAssertEqual(FeedPreview.text(raw), expected)
            let spoken = SpeechTextCleaner.cleanForSpeech(raw)
            XCTAssertEqual(spoken, expected)
            XCTAssertFalse(spoken.contains("vela-tasks"))
            XCTAssertFalse(spoken.contains("coverage"))
        }

        // Core Estonian warning & device-local copy resolves distinctly.
        let enOutcome = RoutineTaskBindingOutcome(runId: "r1", kind: .failed, recordedAt: Date())
        let enWarn = try XCTUnwrap(TasksPresentation.outcomeWarning(for: enOutcome, expectsTasks: true, language: .englishUS))
        let etWarn = try XCTUnwrap(TasksPresentation.outcomeWarning(for: enOutcome, expectsTasks: true, language: .estonian))
        XCTAssertNotEqual(enWarn.title, etWarn.title)
        XCTAssertNotEqual(
            TasksPresentation.suggestionReasonSummary([.ambiguousMailbox], language: .englishUS),
            TasksPresentation.suggestionReasonSummary([.ambiguousMailbox], language: .estonian)
        )
    }

    // MARK: - Auto-Settle Routine Threads & Snooze Awareness

    @MainActor
    func testAutoSettleDisabledByDefaultAndTriggersOnceWhenEnabledUpdatingChatState() async throws {
        let h = try makeHarness()
        let controller = h.controller
        XCTAssertFalse(controller.connection.settings.autoSettleRoutineThreads)

        var serverSettled = false
        var serverUpdatedAt = "2026-12-29T07:31:00Z"
        let routineRow: TaskJSON = [
            "scheduledTaskId": "r-brief",
            "projectId": "p",
            "title": "Morning Brief",
            "enabled": true,
            "boundThreadId": "t-brief",
            "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
        ]
        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [routineRow]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [[
                    "id": "t-brief",
                    "title": "Morning Brief",
                    "status": "completed",
                    "projectId": "p",
                    "updatedAt": serverUpdatedAt,
                    "settled": serverSettled,
                    "archived": false,
                    "latestRunId": "run-1"
                ]]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": [
                        "threadId": "t-brief",
                        "projectId": "p",
                        "latestRunId": "run-1",
                        "settled": serverSettled
                    ],
                    "recentRuns": [[
                        "runId": "run-1",
                        "ordinal": 1,
                        "status": "completed",
                        "startedAt": "2026-12-29T07:30:00Z",
                        "completedAt": "2026-12-29T07:31:00Z"
                    ]],
                    "items": [
                        [
                            "itemId": "u1", "position": 1, "runId": "run-1", "type": "user_message",
                            "sourceThreadId": "t-brief", "visibility": "local", "status": "completed",
                            "messageId": "scheduled-task-message:r-brief:1:scheduled", "text": "Brief"
                        ],
                        [
                            "itemId": "a1", "position": 2, "runId": "run-1", "type": "assistant_message",
                            "sourceThreadId": "t-brief", "visibility": "local", "status": "completed",
                            "text": "Clean prose briefing with no task envelope."
                        ]
                    ]
                ]]]
            case "t3_thread_organize":
                XCTAssertEqual(args["threadId"] as? String, "t-brief")
                XCTAssertEqual(args["action"] as? String, "settle")
                serverSettled = true
                serverUpdatedAt = "2026-12-29T07:31:05Z"
                return ["result": ["structuredContent": [
                    "ok": true,
                    "threadId": "t-brief",
                    "projectId": "p",
                    "action": "settle",
                    "settled": true,
                    "settledAt": "2026-12-29T07:31:05Z",
                    "updatedAt": serverUpdatedAt
                ]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // Disabled (default): zero organize calls, thread stays unsettled in Needs attention.
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)
        XCTAssertEqual(controller.chat.assistantThreads.first?.settled, false)
        XCTAssertEqual(controller.chat.attentionThreads.map(\.id), ["t-brief"])

        // Enable auto-settle and refresh: triggers exactly once and immediately updates ChatStore cache.
        var updatedSettings = controller.connection.settings
        updatedSettings.autoSettleRoutineThreads = true
        controller.connection.saveSettings(updatedSettings)
        h.host.clearCalls()

        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 1)
        XCTAssertEqual(controller.chat.assistantThreads.first?.settled, true)
        XCTAssertTrue(controller.chat.attentionThreads.isEmpty)
        XCTAssertEqual(controller.routineTasks.autoSettledThreadRecord(for: "t-brief")?.runId, "run-1")

        // Subsequent refresh when already settled makes zero organize calls.
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)
    }

    @MainActor
    func testAutoSettleNoOpWhenThreadAlreadySettledByAgent() async throws {
        let h = try makeHarness()
        let controller = h.controller
        var settings = controller.connection.settings
        settings.autoSettleRoutineThreads = true
        controller.connection.saveSettings(settings)

        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-agent",
                    "projectId": "p",
                    "title": "Agent Settled",
                    "enabled": true,
                    "boundThreadId": "t-agent",
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [[
                    "id": "t-agent",
                    "title": "Agent Settled",
                    "status": "completed",
                    "projectId": "p",
                    "updatedAt": "2026-12-29T07:31:00Z",
                    "settled": true,
                    "settledAt": "2026-12-29T07:31:00Z",
                    "latestRunId": "run-1"
                ]]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-agent", "projectId": "p", "latestRunId": "run-1", "settled": true],
                    "recentRuns": [["runId": "run-1", "ordinal": 1, "status": "completed"]],
                    "items": [
                        [
                            "itemId": "u1", "position": 1, "runId": "run-1", "type": "user_message",
                            "sourceThreadId": "t-agent", "visibility": "local", "status": "completed",
                            "messageId": "scheduled-task-message:r-agent:1:scheduled", "text": "Run"
                        ],
                        [
                            "itemId": "a1", "position": 2, "runId": "run-1", "type": "assistant_message",
                            "sourceThreadId": "t-agent", "visibility": "local", "status": "completed",
                            "text": "Done and settled by agent."
                        ]
                    ]
                ]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)
    }

    @MainActor
    func testAutoSettleRespectsManualReopenForSameRunPersistsAcrossReloadReTriggersOnNewerRunAndClearsOnReset() async throws {
        let h = try makeHarness()
        let controller = h.controller
        var settings = controller.connection.settings
        settings.autoSettleRoutineThreads = true
        controller.connection.saveSettings(settings)

        var serverSettled = false
        var latestRun = "run-1"
        var latestOrdinal = 1
        var updatedAt = "2026-12-29T07:31:00Z"
        var runs: [TaskJSON] = [["runId": "run-1", "ordinal": 1, "status": "completed"]]
        var items: [TaskJSON] = [
            [
                "itemId": "u1", "position": 1, "runId": "run-1", "type": "user_message",
                "sourceThreadId": "t-reopen", "visibility": "local", "status": "completed",
                "messageId": "scheduled-task-message:r-reopen:1:scheduled", "text": "Run 1"
            ],
            [
                "itemId": "a1", "position": 2, "runId": "run-1", "type": "assistant_message",
                "sourceThreadId": "t-reopen", "visibility": "local", "status": "completed",
                "text": "First report."
            ]
        ]

        h.host.scriptedResponder = { tool, args in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-reopen",
                    "projectId": "p",
                    "title": "Daily Check",
                    "enabled": true,
                    "boundThreadId": "t-reopen",
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_list":
                return ["result": ["structuredContent": ["threads": [[
                    "id": "t-reopen",
                    "title": "Daily Check",
                    "status": "completed",
                    "projectId": "p",
                    "updatedAt": updatedAt,
                    "settled": serverSettled,
                    "latestRunId": latestRun
                ]]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-reopen", "projectId": "p", "latestRunId": latestRun, "settled": serverSettled],
                    "recentRuns": runs,
                    "items": items
                ]]]
            case "t3_thread_organize":
                let action = args["action"] as? String ?? ""
                if action == "settle" {
                    serverSettled = true
                    updatedAt = "2026-12-29T07:31:10Z"
                    return ["result": ["structuredContent": [
                        "ok": true, "threadId": "t-reopen", "projectId": "p",
                        "action": "settle", "settled": true,
                        "settledAt": updatedAt, "updatedAt": updatedAt
                    ]]]
                } else if action == "unsettle" {
                    serverSettled = false
                    updatedAt = "2026-12-29T07:32:00Z"
                    return ["result": ["structuredContent": [
                        "ok": true, "threadId": "t-reopen", "projectId": "p",
                        "action": "unsettle", "settled": false, "updatedAt": updatedAt
                    ]]]
                }
                return ["result": ["structuredContent": [:]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // First clean run auto-settles t-reopen.
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_organize" && $0.args["action"] as? String == "settle" }.count, 1)
        XCTAssertEqual(controller.chat.assistantThreads.first?.settled, true)

        // User manually reopens (unsettles) t-reopen. Vela must NOT fight the reopen.
        h.host.clearCalls()
        let reopenResult = await controller.chat.organizeThread("t-reopen", action: .unsettle)
        XCTAssertTrue(reopenResult.isConfirmed)
        XCTAssertEqual(controller.chat.assistantThreads.first?.settled, false)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_organize" && $0.args["action"] as? String == "settle" }.count, 0)

        // Reload controller from persisted storage: auto-settled run memory survives restart and still does not re-settle run-1.
        let reloaded = h.reinstantiate()
        reloaded.connection.assistantProjectId = "p"
        XCTAssertEqual(reloaded.routineTasks.autoSettledThreadRecord(for: "t-reopen")?.runId, "run-1")
        h.host.clearCalls()
        await reloaded.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)
        XCTAssertEqual(reloaded.chat.assistantThreads.first?.settled, false)

        // Strictly newer scheduler run (run-2) arrives -> auto-settle triggers again!
        latestRun = "run-2"
        latestOrdinal = 2
        updatedAt = "2026-12-30T07:31:00Z"
        runs.append(["runId": "run-2", "ordinal": latestOrdinal, "status": "completed"])
        items.append(contentsOf: [
            [
                "itemId": "u2", "position": 3, "runId": "run-2", "type": "user_message",
                "sourceThreadId": "t-reopen", "visibility": "local", "status": "completed",
                "messageId": "scheduled-task-message:r-reopen:2:scheduled", "text": "Run 2"
            ],
            [
                "itemId": "a2", "position": 4, "runId": "run-2", "type": "assistant_message",
                "sourceThreadId": "t-reopen", "visibility": "local", "status": "completed",
                "text": "Second report."
            ]
        ])
        h.host.clearCalls()
        await reloaded.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.recordedCalls.filter { $0.tool == "t3_thread_organize" && $0.args["action"] as? String == "settle" }.count, 1)
        XCTAssertEqual(reloaded.chat.assistantThreads.first?.settled, true)
        XCTAssertEqual(reloaded.routineTasks.autoSettledThreadRecord(for: "t-reopen")?.runId, "run-2")

        // Reset clears persisted auto-settled run memory and resets setting to false.
        reloaded.resetLocalState()
        await reloaded.waitForPendingReset()
        XCTAssertNil(reloaded.routineTasks.autoSettledThreadRecord(for: "t-reopen"))
        XCTAssertFalse(reloaded.connection.settings.autoSettleRoutineThreads)
    }

    @MainActor
    func testAutoSettleSkipsManualFollowUpBadTurnsOpenChatDraftsAndHandlesFailuresNonFatally() async throws {
        let h = try makeHarness()
        let controller = h.controller
        var settings = controller.connection.settings
        settings.autoSettleRoutineThreads = true
        controller.connection.saveSettings(settings)

        struct Scenario {
            var threadStatus: String = "completed"
            var summaryLatestRunId: String? = "run-1"
            var waitingForInput: Bool = false
            var runs: [TaskJSON]
            var items: [TaskJSON]
            var organizeFails: Bool = false
        }

        let baseRun: TaskJSON = ["runId": "run-1", "ordinal": 1, "status": "completed"]
        let baseItems: [TaskJSON] = [
            [
                "itemId": "u1", "position": 1, "runId": "run-1", "type": "user_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "messageId": "scheduled-task-message:r-guard:1:scheduled", "text": "Run"
            ],
            [
                "itemId": "a1", "position": 2, "runId": "run-1", "type": "assistant_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "text": "Clean report."
            ]
        ]

        var scenario = Scenario(runs: [baseRun], items: baseItems)

        h.host.scriptedResponder = { tool, _ in
            switch tool {
            case "t3_project_list":
                return ["result": ["structuredContent": ["projects": [["id": "p", "title": "Assistant"]]]]]
            case "list_scheduled_tasks":
                return ["result": ["structuredContent": ["tasks": [[
                    "scheduledTaskId": "r-guard",
                    "projectId": "p",
                    "title": "Guarded Routine",
                    "enabled": true,
                    "boundThreadId": "t-guard",
                    "schedule": ["type": "fixed_time", "timeOfDay": "07:30"]
                ]]]]]
            case "t3_thread_list":
                var row: TaskJSON = [
                    "id": "t-guard",
                    "title": "Guarded Routine",
                    "status": scenario.threadStatus,
                    "projectId": "p",
                    "updatedAt": "2026-12-29T07:31:00Z",
                    "settled": false,
                    "waitingForInput": scenario.waitingForInput
                ]
                if let latest = scenario.summaryLatestRunId { row["latestRunId"] = latest }
                return ["result": ["structuredContent": ["threads": [row]]]]
            case "t3_thread_read":
                return ["result": ["structuredContent": [
                    "thread": ["threadId": "t-guard", "projectId": "p"],
                    "recentRuns": scenario.runs,
                    "items": scenario.items
                ]]]
            case "t3_thread_organize":
                if scenario.organizeFails {
                    return ["result": ["isError": true, "content": [["type": "text", "text": "Permission denied"]]]]
                }
                return ["result": ["structuredContent": [
                    "ok": true, "threadId": "t-guard", "projectId": "p",
                    "action": "settle", "settled": true, "updatedAt": "2026-12-29T07:31:05Z"
                ]]]
            default:
                return ["result": ["structuredContent": [:]]]
            }
        }

        // 1. Skips when bound thread is open in Chat.
        controller.chat.openThreadInChat("t-guard")
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)
        controller.chat.chatRoute = nil

        // 2. Skips when bound thread has an unsent draft or pending send.
        let route = ChatRoute(serverID: h.server.id, destination: .thread("t-guard"))
        controller.chat.drafts[route] = "Draft follow-up"
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)
        controller.chat.drafts[route] = nil

        controller.chat.pending[route] = PendingSend(text: "Pending follow-up", model: nil, destination: .thread("t-guard"))
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)
        controller.chat.pending[route] = nil

        // 3. Skips when manual user follow-up exists after the routine run (even if summary.latestRunId lags).
        scenario.summaryLatestRunId = "run-1"
        scenario.runs = [
            baseRun,
            ["runId": "run-manual-2", "ordinal": 2, "status": "completed"]
        ]
        scenario.items = baseItems + [
            [
                "itemId": "u-man", "position": 3, "runId": "run-manual-2", "type": "user_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "messageId": "chat-manual-1", "text": "Can you check one more thing?"
            ],
            [
                "itemId": "a-man", "position": 4, "runId": "run-manual-2", "type": "assistant_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "text": "Sure!"
            ]
        ]
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)

        scenario.summaryLatestRunId = "run-manual-2"
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)

        // 4. Skips on failed, waiting, running, malformed, and incomplete routine turns.
        var nextOrd = 3
        var nextPos = 5
        for badStatus in ["failed", "waiting", "running"] {
            let runId = "run-\(badStatus)"
            scenario.threadStatus = badStatus
            scenario.summaryLatestRunId = runId
            scenario.waitingForInput = badStatus == "waiting"
            scenario.runs = [baseRun, ["runId": runId, "ordinal": nextOrd, "status": badStatus]]
            scenario.items = baseItems + [[
                "itemId": "u-\(badStatus)", "position": nextPos, "runId": runId, "type": "user_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "messageId": "scheduled-task-message:r-guard:\(nextOrd):scheduled", "text": "Run"
            ]]
            h.host.clearCalls()
            await controller.refreshWorkspace(silent: false)
            XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0, "Should skip \(badStatus)")
            // Advance cursor history if failed run was committed (failed is terminal).
            if badStatus == "failed" {
                nextOrd += 1
                nextPos += 1
            }
        }

        // Preserve latest committed cursor ("run-failed") in history for subsequent turns.
        let failedRun: TaskJSON = ["runId": "run-failed", "ordinal": 3, "status": "failed"]
        let failedPrompt: TaskJSON = [
            "itemId": "u-failed", "position": 5, "runId": "run-failed", "type": "user_message",
            "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
            "messageId": "scheduled-task-message:r-guard:3:scheduled", "text": "Run"
        ]

        // 5. Skips on incomplete assistant reply (missing assistant message for completed run).
        scenario = Scenario(
            threadStatus: "completed",
            summaryLatestRunId: "run-incomplete",
            runs: [baseRun, failedRun, ["runId": "run-incomplete", "ordinal": 4, "status": "completed"]],
            items: baseItems + [failedPrompt, [
                "itemId": "u-inc", "position": 6, "runId": "run-incomplete", "type": "user_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "messageId": "scheduled-task-message:r-guard:4:scheduled", "text": "Run"
            ]]
        )
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)

        // 6. Skips on malformed vela-tasks block.
        let malformedRun: TaskJSON = ["runId": "run-malformed", "ordinal": 5, "status": "completed"]
        let malformedItems: [TaskJSON] = [
            [
                "itemId": "u-mal", "position": 7, "runId": "run-malformed", "type": "user_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "messageId": "scheduled-task-message:r-guard:5:scheduled", "text": "Run"
            ],
            [
                "itemId": "a-mal", "position": 8, "runId": "run-malformed", "type": "assistant_message",
                "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                "text": "Report.\n\n```vela-tasks\n{invalid json\n```"
            ]
        ]
        scenario = Scenario(
            threadStatus: "completed",
            summaryLatestRunId: "run-malformed",
            runs: [baseRun, failedRun, malformedRun],
            items: baseItems + [failedPrompt] + malformedItems
        )
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 0)

        // 7. Non-fatal organize failure does not fail routine sync or set noisy alerts.
        scenario = Scenario(
            threadStatus: "completed",
            summaryLatestRunId: "run-clean-err",
            runs: [baseRun, failedRun, malformedRun, ["runId": "run-clean-err", "ordinal": 6, "status": "completed"]],
            items: baseItems + [failedPrompt] + malformedItems + [
                [
                    "itemId": "u-err", "position": 9, "runId": "run-clean-err", "type": "user_message",
                    "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                    "messageId": "scheduled-task-message:r-guard:6:scheduled", "text": "Run"
                ],
                [
                    "itemId": "a-err", "position": 10, "runId": "run-clean-err", "type": "assistant_message",
                    "sourceThreadId": "t-guard", "visibility": "local", "status": "completed",
                    "text": "Clean summary."
                ]
            ],
            organizeFails: true
        )
        h.host.clearCalls()
        await controller.refreshWorkspace(silent: false)
        XCTAssertEqual(h.host.calls.filter { $0 == "t3_thread_organize" }.count, 1)
        XCTAssertNil(controller.chat.workspaceError)
        XCTAssertNil(controller.routineTasks.lastSyncError)
        XCTAssertEqual(controller.chat.assistantThreads.first?.settled, false)
    }

    @MainActor
    func testSnoozedCompletedThreadsStayOutOfAttentionFeedButRemainSearchable() throws {
        let h = try makeHarness()
        let chat = h.controller.chat
        let fixedNow = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-29T12:00:00Z"))
        chat.dailyNow = { fixedNow }

        let activeCompleted = T3ThreadSummary(
            id: "thr-active",
            title: "Active Review",
            status: "completed",
            projectId: "p",
            settled: false
        )
        let snoozedCompleted = T3ThreadSummary(
            id: "thr-snoozed",
            title: "Deferred Proposal",
            status: "completed",
            projectId: "p",
            settled: false,
            snoozedUntil: "2026-12-30T09:00:00Z"
        )
        let expiredSnooze = T3ThreadSummary(
            id: "thr-expired",
            title: "Woken Follow-Up",
            status: "completed",
            projectId: "p",
            settled: false,
            snoozedUntil: "2026-12-29T10:00:00Z"
        )
        chat.assistantThreads = [activeCompleted, snoozedCompleted, expiredSnooze]

        XCTAssertEqual(chat.attentionThreads.map(\.id), ["thr-active", "thr-expired"])
        let searchSnapshot = chat.searchSnapshot(for: "Deferred")
        XCTAssertEqual(searchSnapshot.threads.map(\.id), ["thr-snoozed"])
    }
}

// MARK: - Test Doubles

private enum TestStorageError: Error, LocalizedError {
    case diskFull
    case deleteDenied

    var errorDescription: String? {
        switch self {
        case .diskFull: return "Simulated write failure"
        case .deleteDenied: return "Simulated delete failure"
        }
    }
}

private final class FailingDeleteSecretStore: SecretStoreProtocol, Sendable {
    func save(_ data: Data, forKey key: String) throws {}
    func load(forKey key: String) throws -> Data? { nil }
    func delete(forKey key: String) throws { throw KeychainError.unhandledStatus(errSecInteractionNotAllowed) }
    func deleteAll() throws { throw KeychainError.unhandledStatus(errSecInteractionNotAllowed) }
}

private final class ControllableTaskPersistence: RoutineTaskPersistence, @unchecked Sendable {
    private let backing: FileRoutineTaskPersistence
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var loadCount = 0
        var saveCount = 0
        var nextSaveError: Error?
        var shouldFailDelete = false
        var holdNextSaveExpectation: XCTestExpectation?
        var heldContinuation: CheckedContinuation<Void, Never>?
        var pendingRelease = false
    }

    init(backing: FileRoutineTaskPersistence) {
        self.backing = backing
    }

    var loadCount: Int { lock.withLock { $0.loadCount } }
    var saveCount: Int { lock.withLock { $0.saveCount } }

    var shouldFailDelete: Bool {
        get { lock.withLock { $0.shouldFailDelete } }
        set { lock.withLock { $0.shouldFailDelete = newValue } }
    }

    func failNextSave(with error: Error) {
        lock.withLock { $0.nextSaveError = error }
    }

    func holdNextSave() -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "Persistence save entered")
        lock.withLock {
            $0.holdNextSaveExpectation = expectation
            $0.pendingRelease = false
        }
        return expectation
    }

    func releaseHeldSave() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock { state in
            if let cont = state.heldContinuation {
                state.heldContinuation = nil
                return cont
            }
            state.pendingRelease = true
            return nil
        }
        continuation?.resume()
    }

    func load() throws -> Data? {
        lock.withLock { $0.loadCount += 1 }
        return try backing.load()
    }

    func save(_ data: Data) async throws {
        let (error, expectation): (Error?, XCTestExpectation?) = lock.withLock { state in
            state.saveCount += 1
            let err = state.nextSaveError
            state.nextSaveError = nil
            let exp = state.holdNextSaveExpectation
            state.holdNextSaveExpectation = nil
            return (err, exp)
        }
        if let expectation {
            expectation.fulfill()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock { state in
                    if state.pendingRelease {
                        state.pendingRelease = false
                        return true
                    }
                    state.heldContinuation = continuation
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        }
        if let error {
            throw error
        }
        try await backing.save(data)
    }

    func delete() throws {
        let fail = lock.withLock { $0.shouldFailDelete }
        if fail { throw TestStorageError.deleteDenied }
        try backing.delete()
    }
}

private typealias TaskJSON = [String: Any]

@MainActor
private final class TaskHistoryHost {
    var replyText: String = ""
    var calls: [String] = []
    var allCalls: [String] = []
    var recordedCalls: [(tool: String, args: TaskJSON)] = []
    var uploadPosts: [(path: String, bytes: Data)] = []
    var scriptedResponder: ((String, TaskJSON) -> TaskJSON?)?
    var scriptedError: ((String, TaskJSON) -> Error?)?
    private var gate: XCTestExpectation?
    private var gateMatcher: ((String, TaskJSON) -> Bool)?
    private var resume: (() -> Void)?

    func clearCalls() {
        calls = []
        recordedCalls = []
        uploadPosts = []
    }

    func holdNextResponse(matching predicate: ((String, TaskJSON) -> Bool)? = nil) -> XCTestExpectation {
        let exp = XCTestExpectation(description: "Host received MCP request")
        gate = exp
        gateMatcher = predicate
        return exp
    }

    func release() {
        gate = nil
        gateMatcher = nil
        resume?()
        resume = nil
    }

    func respond(_ body: TaskJSON, send: @escaping (Result<TaskJSON, Error>) -> Void) {
        let params = body["params"] as? TaskJSON
        guard let tool = params?["name"] as? String else { return send(.success(["result": TaskJSON()])) }
        let args = params?["arguments"] as? TaskJSON ?? [:]
        calls.append(tool)
        allCalls.append(tool)
        recordedCalls.append((tool, args))

        if let error = scriptedError?(tool, args) {
            if let gate, gateMatcher?(tool, args) ?? true {
                self.gate = nil
                self.gateMatcher = nil
                resume = { send(.failure(error)) }
                gate.fulfill()
            } else {
                send(.failure(error))
            }
            return
        }

        let reply: TaskJSON
        if let scripted = scriptedResponder?(tool, args) {
            reply = scripted
        } else {
            var payload: TaskJSON = [:]
            switch tool {
            case "t3_project_list":
                payload["projects"] = [["id": "p", "title": "Assistant"]]
            case "t3_thread_list":
                payload["threads"] = []
            case "list_scheduled_tasks":
                payload["tasks"] = []
            case "t3_thread_read":
                payload["thread"] = ["threadId": "t-bound", "projectId": "p"]
                payload["recentRuns"] = [["runId": "run-1", "ordinal": 1, "status": "completed",
                                          "startedAt": "2026-12-20T07:30:00Z", "completedAt": "2026-12-20T07:31:00Z"]]
                let common: TaskJSON = ["sourceThreadId": "t-bound", "visibility": "local", "status": "completed", "runId": "run-1"]
                payload["items"] = [
                    common.merging(["itemId": "u1", "position": 1, "type": "user_message",
                                    "messageId": "scheduled-task-message:r-email:1:scheduled"]) { $1 },
                    common.merging(["itemId": "a1", "position": 2, "type": "assistant_message", "text": replyText]) { $1 }
                ]
            default:
                payload = [:]
            }
            reply = ["result": ["structuredContent": payload]]
        }

        if let gate, gateMatcher?(tool, args) ?? true {
            self.gate = nil
            self.gateMatcher = nil
            resume = { send(.success(reply)) }
            gate.fulfill()
        } else {
            send(.success(reply))
        }
    }
}

private final class TaskHistoryProtocol: URLProtocol {
    @MainActor static var hosts: [String: TaskHistoryHost] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        nonisolated(unsafe) let proto = self
        Task { @MainActor in
            do {
                guard let url = proto.request.url, let host = Self.hosts[url.host ?? ""] else {
                    throw URLError(.badURL)
                }
                if url.path.hasPrefix("/api/attachments/upload/") {
                    var bytes = proto.request.httpBody ?? Data()
                    if let stream = proto.request.httpBodyStream {
                        stream.open()
                        defer { stream.close() }
                        var buffer = [UInt8](repeating: 0, count: 256)
                        while true {
                            let count = stream.read(&buffer, maxLength: buffer.count)
                            if count <= 0 { break }
                            bytes.append(contentsOf: buffer.prefix(count))
                        }
                    }
                    host.uploadPosts.append((url.path, bytes))
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                    proto.client?.urlProtocol(proto, didLoad: Data("{}".utf8))
                    proto.client?.urlProtocolDidFinishLoading(proto)
                    return
                }
                let raw: Any
                if let data = proto.request.httpBody {
                    raw = try JSONSerialization.jsonObject(with: data)
                } else if let stream = proto.request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    raw = try JSONSerialization.jsonObject(with: stream)
                } else {
                    throw URLError(.cannotParseResponse)
                }
                guard let body = raw as? TaskJSON else { throw URLError(.cannotParseResponse) }
                host.respond(body) { outcome in
                    switch outcome {
                    case .failure(let error):
                        proto.client?.urlProtocol(proto, didFailWithError: error)
                    case .success(let reply):
                        var rpc = reply
                        rpc["jsonrpc"] = "2.0"
                        rpc["id"] = body["id"] ?? 0
                        do {
                            let data = try JSONSerialization.data(withJSONObject: rpc)
                            let response = HTTPURLResponse(
                                url: url, statusCode: 200, httpVersion: nil,
                                headerFields: ["Content-Type": "application/json"]
                            )!
                            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                            proto.client?.urlProtocol(proto, didLoad: data)
                            proto.client?.urlProtocolDidFinishLoading(proto)
                        } catch {
                            proto.client?.urlProtocol(proto, didFailWithError: error)
                        }
                    }
                }
            } catch {
                proto.client?.urlProtocol(proto, didFailWithError: error)
            }
        }
    }
}
