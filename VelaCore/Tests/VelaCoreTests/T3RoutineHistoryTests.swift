import Foundation
import XCTest
@testable import VelaCore

final class T3RoutineHistoryTests: XCTestCase {
    private let routine = T3ScheduledRoutine(id: "schedule", title: "Shared title", prompt: nil,
        enabled: true, schedule: .init(type: .interval), projectId: "project", boundThreadId: "checks")

    private func item(_ run: String, _ position: Int, _ overrides: [String: String] = [:]) -> [String: Any] {
        let receipt = "scheduled-task-message:schedule:\(position):scheduled"
        var fields: [String: Any] = [
            "position": position, "runId": run, "type": "user_message", "status": "completed",
            "sourceThreadId": "checks", "visibility": "local", "messageId": receipt, "text": receipt
        ]
        for (key, value) in overrides { fields[key] = value }
        return fields
    }

    func testMatchedScheduledRunsNewestFirst() async throws {
        let items = [
            item("old", 2), item("metadata-missing", 4),
            item("other", 5, ["messageId": "scheduled-task-message:schedule:other:5:manual"]),
            item("chat", 6, ["messageId": "ordinary"]),
            item("new", 7, ["messageId": "scheduled-task-message:schedule:7:manual"]),
            item("different", 8, ["messageId": "scheduled-task-message:other:8:scheduled"])
        ]
        let runs = try await read(items, [
            ["runId": "old", "status": "failed", "startedAt": "2026-12-10T00:00:00Z",
             "completedAt": "2026-12-10T00:01:00Z"],
            ["runId": "new", "status": "running"]
        ] + ["other", "chat", "different", "receipt-missing"].map { ["runId": $0, "status": "completed"] })
        XCTAssertEqual(runs, [
            T3RoutineRun(id: "new", status: "running", startedAt: nil, completedAt: nil, manual: true),
            T3RoutineRun(id: "old", status: "failed", startedAt: "2026-12-10T00:00:00Z",
                         completedAt: "2026-12-10T00:01:00Z", manual: false)
        ])
    }

    func testLatestReportKeepsTruncatedPreviewAndDoesNotReuseEarlierAnswerAfterFailure() async throws {
        let rows = [item("old", 1), item("old", 2, ["type": "assistant_message", "text": "Friday"]),
                    item("new", 3), item("new", 4, ["type": "assistant_message", "text": "Wednesday"])]
        let old = ["runId": "old", "status": "completed"]
        for metadata in [[old], [old, ["runId": "new", "status": "failed"]]] {
            let history = try await read(rows, metadata)
            XCTAssertNil(history.first(where: { !$0.isPreviousReport })?.report)
            XCTAssertTrue(history.last?.isPreviousReport == true)
            XCTAssertEqual(history.last?.report, "Friday")
        }
        let metadata = [old, ["runId": "new", "status": "completed"]]
        let success = try await read(rows, metadata)
        XCTAssertEqual(success.first?.report, "Wednesday")

        var truncated = rows
        truncated[3]["textTruncated"] = true
        let partial = try await read(truncated, metadata)
        XCTAssertEqual(partial.first?.report, "Wednesday")
        XCTAssertTrue(partial.first?.reportIsPartial == true)
        XCTAssertFalse(success.first?.reportIsPartial == true)
    }

    func testChatTurnsWithoutSchedulerReceiptsNeverBecomeReports() async throws {
        let items: [[String: Any]] = [
            ["position": 1, "runId": "r1", "type": "user_message", "messageId": "msg-1", "text": "Prompt"],
            ["position": 2, "runId": "r1", "type": "assistant_message", "text": "Earlier report"],
            ["position": 3, "runId": "r2", "type": "user_message", "messageId": "msg-2", "text": "Prompt"],
            ["position": 4, "runId": "r2", "type": "assistant_message", "text": "Latest preview", "textTruncated": true]
        ]
        let runs = try await read(items, [
            ["runId": "r1", "status": "completed", "startedAt": "2026-12-10T00:00:00Z"],
            ["runId": "r2", "status": "succeeded", "startedAt": "2026-12-11T00:00:00Z"]
        ])
        XCTAssertTrue(runs.isEmpty)
        let replyOnly = try await read([
            ["position": 1, "type": "assistant_message", "text": "Standalone reply"]
        ], [])
        XCTAssertTrue(replyOnly.isEmpty)
    }

    func testFollowUpCannotReplaceVerifiedReportOrShareAnAmbiguousRun() async throws {
        let receipt = [item("check", 1), item("check", 2, ["type": "assistant_message", "text": "Hotel deadline"])]
        let chat = [item("chat", 3, ["messageId": "chat-follow-up"]),
                    item("chat", 4, ["type": "assistant_message", "text": "Draft reply"])]
        let runs = [["runId": "check", "status": "completed"], ["runId": "chat", "status": "completed"]]
        let verified = try await read(receipt + chat, runs)
        XCTAssertEqual(verified.map { $0.report }, ["Hotel deadline"])
        let ambiguous = try await read(receipt + [item("check", 3, ["messageId": "chat-follow-up"])], runs)
        XCTAssertTrue(ambiguous.isEmpty)
    }

    func testExcludesRunsTaggedForAnotherSchedule() async throws {
        let items = [
            item("other-run", 1, ["messageId": "scheduled-task-message:other:1:scheduled"]),
            item("other-run", 2, ["type": "assistant_message", "text": "Other routine"])
        ]
        let runs = try await read(items, [["runId": "other-run", "status": "completed"]])
        XCTAssertEqual(runs, [])
    }

    func testRejectsMismatchedProjectOrThreadAndMissingBinding() async throws {
        for (project, thread) in [("other", "checks"), ("project", "elsewhere"), ("project", "checks")] {
            var target = routine
            if project == "project" && thread == "checks" { target.boundThreadId = nil }
            do {
                _ = try await read([], [], project: project, thread: thread, target: target)
                XCTFail("Accepted invalid routine scope")
            } catch T3MCPError.invalidResponse { }
        }
    }

    // MARK: - Verified Task History & Incremental Reads

    func testManualAndScheduledRunsIncrementalCursorAndExclusions() async throws {
        let report1 = Self.envelopeReport(
            prose: "Alex asked to confirm the booking by Friday.",
            coverage: "complete",
            tasks: [[
                "source": "gmail",
                "threadId": "11111111111111d1",
                "key": "11111111111111d2:confirm_booking",
                "title": "Confirm booking with Alex",
                "dueAt": "2026-12-25",
                "revision": "11111111111111d2",
                "action": "draft_reply"
            ]]
        )
        let report2 = Self.envelopeReport(
            prose: "Deadline moved to Wednesday and one weak item needs review.",
            coverage: "partial",
            issues: ["Older mailbox labels timed out"],
            tasks: [
                [
                    "source": "gmail",
                    "threadId": "11111111111111d1",
                    "key": "11111111111111d2:confirm_booking",
                    "title": "Confirm booking with Alex",
                    "dueAt": "2026-12-23T17:00:00+02:00",
                    "revision": "222222221122",
                    "action": "draft_reply"
                ],
                [
                    "source": "gmail",
                    "threadId": "11111111111111d9",
                    "title": "Review unsigned contract"
                ]
            ]
        )

        let items: [[String: Any]] = [
            // Run 1: scheduled, multiple assistant messages + inherited & incomplete messages after it
            Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
            Self.assistantItem(run: "r1", pos: 2, itemId: "a1-early", text: "Checking Gmail now..."),
            Self.assistantItem(run: "r1", pos: 3, itemId: "a1-final", text: report1),
            Self.assistantItem(run: "r1", pos: 4, itemId: "a1-inherited", text: "Wrong thread", sourceThreadId: "other"),
            Self.assistantItem(run: "r1", pos: 5, itemId: "a1-hidden", text: "Hidden", visibility: "inherited"),
            Self.assistantItem(run: "r1", pos: 6, itemId: "a1-incomplete", text: "Partial stream", status: "in_progress"),
            // Ordinary Chat turn in between
            Self.chatPromptItem(run: "r-chat", pos: 7, text: "Can you draft a reply?"),
            Self.assistantItem(run: "r-chat", pos: 8, itemId: "a-chat", text: report2),
            // Another schedule in the same thread
            Self.promptItem(run: "r-other-sched", pos: 9, scheduleID: "other", seq: 1, trigger: "scheduled"),
            Self.assistantItem(run: "r-other-sched", pos: 10, itemId: "a-other", text: report2),
            // Inherited prompt claiming our schedule ID
            Self.promptItem(run: "r-inh", pos: 11, seq: 2, trigger: "scheduled", visibility: "inherited"),
            Self.assistantItem(run: "r-inh", pos: 12, itemId: "a-inh", text: report2),
            // Ambiguous run: two local prompts share one runId
            Self.promptItem(run: "r-ambig-prompt", pos: 13, seq: 3, trigger: "scheduled"),
            Self.chatPromptItem(run: "r-ambig-prompt", pos: 14, text: "Injected follow-up"),
            Self.assistantItem(run: "r-ambig-prompt", pos: 15, itemId: "a-ambig-p", text: report2),
            // Ambiguous run: duplicate recentRuns entry
            Self.promptItem(run: "r-ambig-meta", pos: 16, seq: 4, trigger: "scheduled"),
            Self.assistantItem(run: "r-ambig-meta", pos: 17, itemId: "a-ambig-m", text: report2),
            // Ambiguous runs: duplicate ordinal across two runs
            Self.promptItem(run: "r-dup-ord-1", pos: 18, seq: 5, trigger: "scheduled"),
            Self.assistantItem(run: "r-dup-ord-1", pos: 19, itemId: "a-dup-1", text: report2),
            Self.promptItem(run: "r-dup-ord-2", pos: 20, seq: 6, trigger: "scheduled"),
            Self.assistantItem(run: "r-dup-ord-2", pos: 21, itemId: "a-dup-2", text: report2),
            // Run 2: manual run after all the noise
            Self.promptItem(run: "r2", pos: 22, seq: 7, trigger: "manual"),
            Self.assistantItem(run: "r2", pos: 23, itemId: "a2-final", text: report2),
            // Trailing ordinary Chat turn must not hide r2 as latest
            Self.chatPromptItem(run: "r-chat-after", pos: 24, text: "Thanks!"),
            Self.assistantItem(run: "r-chat-after", pos: 25, itemId: "a-chat-after", text: "You're welcome.")
        ]
        let runs: [[String: Any]] = [
            Self.runMeta("r1", ordinal: 1, status: "completed", startedAt: "2026-12-20T08:00:00Z", completedAt: "2026-12-20T08:01:00Z"),
            Self.runMeta("r-chat", ordinal: 2, status: "completed"),
            Self.runMeta("r-other-sched", ordinal: 3, status: "completed"),
            Self.runMeta("r-inh", ordinal: 4, status: "completed"),
            Self.runMeta("r-ambig-prompt", ordinal: 5, status: "completed"),
            Self.runMeta("r-ambig-meta", ordinal: 6, status: "completed"),
            Self.runMeta("r-ambig-meta", ordinal: 6, status: "completed"),
            Self.runMeta("r-dup-ord-1", ordinal: 7, status: "completed"),
            Self.runMeta("r-dup-ord-2", ordinal: 7, status: "completed"),
            Self.runMeta("r2", ordinal: 8, status: "succeeded", startedAt: "2026-12-21T09:00:00Z", completedAt: "2026-12-21T09:01:00Z"),
            Self.runMeta("r-chat-after", ordinal: 9, status: "completed")
        ]

        let state = TestBox<(items: [[String: Any]], runs: [[String: Any]])>((items, runs))

        let (client, cleanup, calls) = try makeTransportClient { args in
            if args["itemId"] != nil {
                XCTFail("Unexpected fullText request for non-truncated items: \(args)")
            }
            return state.withLock { Self.pagePayload(items: $0.items, runs: $0.runs) }
        }
        defer { cleanup() }

        let first = try await client.readRoutineHistory(for: routine)
        XCTAssertTrue(first.isComplete)
        XCTAssertNil(first.historyGap)
        XCTAssertEqual(first.observations.map(\.runId), ["r1", "r2"])
        XCTAssertEqual(first.observations.map(\.ordinal), [1, 8])
        XCTAssertEqual(first.observations.map(\.manual), [false, true])
        XCTAssertEqual(first.observations.map(\.isLatestRun), [false, true])
        XCTAssertEqual(first.observations[0].assistantItemId, "a1-final")
        XCTAssertEqual(first.observations[0].presentationProse, "Alex asked to confirm the booking by Friday.")
        XCTAssertEqual(first.observations[0].coverage, .complete)
        XCTAssertEqual(first.observations[0].tasks.count, 1)
        XCTAssertEqual(first.observations[1].assistantItemId, "a2-final")
        XCTAssertEqual(first.observations[1].presentationProse, "Deadline moved to Wednesday and one weak item needs review.")
        XCTAssertEqual(first.observations[1].coverage, .partial)
        XCTAssertEqual(first.observations[1].sourceIssues, ["Older mailbox labels timed out"])
        XCTAssertEqual(first.observations[1].tasks.count, 1)
        XCTAssertEqual(first.observations[1].suggestions.count, 1)
        XCTAssertEqual(first.observations[1].suggestions[0].reasons, [.missingOrInvalidKey])
        XCTAssertEqual(first.nextCursor, T3RoutineHistoryCursor(runId: "r2", ordinal: 8))
        XCTAssertEqual(first.latestRunId, "r2")
        XCTAssertEqual(first.latestReportObservation?.runId, "r2")

        // Reading again at the same cursor returns no observations in one call.
        let idle = try await client.readRoutineHistory(for: routine, since: first.nextCursor)
        XCTAssertTrue(idle.isComplete)
        XCTAssertNil(idle.historyGap)
        XCTAssertTrue(idle.observations.isEmpty)
        XCTAssertEqual(idle.nextCursor, first.nextCursor)
        XCTAssertEqual(idle.latestRunId, "r2")
        XCTAssertEqual(calls().count, 2)

        // Even if an earlier seen run (r1) appears truncated on a later poll, unseen-only reading
        // never fetches fullText for runs at or before the cursor.
        state.withLock {
            $0.items[2]["textTruncated"] = true
            $0.items[2]["nextTextOffset"] = 10
            $0.items.append(Self.promptItem(run: "r3", pos: 26, seq: 8, trigger: "scheduled"))
            $0.items.append(Self.assistantItem(run: "r3", pos: 27, itemId: "a3", text: "All quiet today."))
            $0.runs.append(Self.runMeta("r3", ordinal: 10, status: "completed"))
        }

        let second = try await client.readRoutineHistory(for: routine, since: first.nextCursor)
        XCTAssertTrue(second.isComplete)
        XCTAssertEqual(second.observations.map(\.runId), ["r3"])
        XCTAssertEqual(second.observations[0].outcome, .proseOnly)
        XCTAssertEqual(second.observations[0].presentationProse, "All quiet today.")
        XCTAssertEqual(second.nextCursor, T3RoutineHistoryCursor(runId: "r3", ordinal: 10))
    }

    func testAcceptsDesktopAuthoredRoutineWithoutVelaSuffixAndPreservesOrdinaryReader() async throws {
        let desktopRoutine = T3ScheduledRoutine(
            id: "desktop-routine",
            title: "Morning Mail Check",
            prompt: "Review Gmail and append a vela-tasks JSON block.",
            enabled: true,
            schedule: .init(type: .fixedTime, timeOfDay: "08:00"),
            projectId: "project",
            boundThreadId: "checks"
        )
        XCTAssertFalse(RoutineTaskPromptContract.hasContract(desktopRoutine.prompt ?? ""))

        let report = Self.envelopeReport(
            prose: "Invoice from Acme is due tomorrow.",
            coverage: "complete",
            tasks: [[
                "source": "gmail",
                "threadId": "11111111111111aa",
                "key": "11111111111111bb:pay_invoice",
                "title": "Pay Acme invoice",
                "dueAt": "2026-12-22",
                "action": "review"
            ]]
        )
        let pageBox = TestBox(Self.pagePayload(
            items: [
                Self.promptItem(run: "d1", pos: 1, scheduleID: "desktop-routine", seq: 1, trigger: "scheduled"),
                Self.assistantItem(run: "d1", pos: 2, itemId: "da1", text: report)
            ],
            runs: [Self.runMeta("d1", ordinal: 1, status: "completed")]
        ))

        let (client, cleanup, _) = try makeTransportClient { _ in pageBox.value }
        defer { cleanup() }

        let result = try await client.readRoutineHistory(for: desktopRoutine)
        XCTAssertEqual(result.observations.count, 1)
        XCTAssertEqual(result.observations[0].presentationProse, "Invoice from Acme is due tomorrow.")
        XCTAssertEqual(result.observations[0].tasks.map(\.title), ["Pay Acme invoice"])
        XCTAssertEqual(result.observations[0].coverage, .complete)

        // Ordinary report reader remains preserved.
        let ordinaryRuns = try await client.recentRoutineRuns(for: desktopRoutine)
        XCTAssertEqual(ordinaryRuns.count, 1)
        XCTAssertEqual(ordinaryRuns[0].id, "d1")
        XCTAssertEqual(ordinaryRuns[0].report, report)
    }

    func testInitialImportFollowsEarlierPositionEvenWhenHasMoreOnlyIndicatesNewerMessages() async throws {
        // A backward read of the oldest page has newer messages but no earlierPosition.
        let (client, cleanup, calls) = try makeTransportClient { args in
            let runs = [
                Self.runMeta("r1", ordinal: 1, status: "completed"),
                Self.runMeta("r2", ordinal: 2, status: "completed")
            ]
            switch args["beforePosition"] as? Int {
            case nil:
                return Self.pagePayload(items: [
                    Self.assistantItem(run: "r2", pos: 17, itemId: "a2", text: "Second")
                ], runs: runs, earlierPosition: 17, hasMore: false)
            case 17:
                return Self.pagePayload(items: [
                    Self.assistantItem(run: "r1", pos: 4, itemId: "a1", text: "First"),
                    Self.promptItem(run: "r2", pos: 9, seq: 2, trigger: "manual")
                ], runs: runs, earlierPosition: 4, hasMore: true)
            case 4:
                return Self.pagePayload(items: [
                    Self.promptItem(run: "r1", pos: 0, seq: 1, trigger: "scheduled")
                ], runs: runs, hasMore: true)
            default:
                throw T3MCPError.invalidResponse("Unexpected history position")
            }
        }
        defer { cleanup() }

        let result = try await client.readRoutineHistory(for: routine, since: nil)
        XCTAssertTrue(result.isComplete)
        XCTAssertNil(result.historyGap)
        XCTAssertEqual(result.observations.map(\.runId), ["r1", "r2"])
        XCTAssertEqual(result.observations.map(\.presentationProse), ["First", "Second"])
        XCTAssertEqual(result.nextCursor, T3RoutineHistoryCursor(runId: "r2", ordinal: 2))
        XCTAssertEqual(calls().count, 3)
    }

    func testPaginationDeduplicatesOverlappingPagesAndHandlesSplitRunAcrossBoundary() async throws {
        let report2 = Self.envelopeReport(
            prose: "Second run split across pages.",
            coverage: "complete",
            tasks: [[
                "source": "gmail",
                "threadId": "1111111111111101",
                "key": "1111111111111102:reply_vendor",
                "title": "Reply to vendor"
            ]]
        )
        let report3 = Self.envelopeReport(
            prose: "Third run on newest page.",
            coverage: "complete",
            tasks: []
        )

        let allRuns: [[String: Any]] = [
            Self.runMeta("r1", ordinal: 1, status: "completed"),
            Self.runMeta("r2", ordinal: 2, status: "completed"),
            Self.runMeta("r3", ordinal: 3, status: "completed")
        ]

        // Page 1 starts with r2's assistant message (prompt is on Page 2) and overlaps r3's prompt on Page 2.
        let page1 = Self.pagePayload(
            items: [
                Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: report2),
                Self.promptItem(run: "r3", pos: 5, seq: 3, trigger: "scheduled"),
                Self.assistantItem(run: "r3", pos: 6, itemId: "a3", text: report3)
            ],
            runs: allRuns,
            earlierPosition: 5,
            hasMore: true
        )
        // Page 2 overlaps positions 4 and 5 (including r3's prompt!) and reaches cursor r1 at position 1.
        let page2 = Self.pagePayload(
            items: [
                Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: "Earlier"),
                Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "manual"),
                Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: report2),
                Self.promptItem(run: "r3", pos: 5, seq: 3, trigger: "scheduled")
            ],
            runs: allRuns,
            earlierPosition: nil,
            hasMore: false
        )

        let pagesBox = TestBox((page1, page2))
        let (client, cleanup, calls) = try makeTransportClient { args in
            if args["beforePosition"] == nil { return pagesBox.value.0 }
            XCTAssertEqual(args["beforePosition"] as? Int, 5)
            return pagesBox.value.1
        }
        defer { cleanup() }

        let result = try await client.readRoutineHistory(
            for: routine,
            since: T3RoutineHistoryCursor(runId: "r1", ordinal: 1)
        )
        XCTAssertTrue(result.isComplete)
        XCTAssertNil(result.historyGap)
        XCTAssertEqual(result.observations.map(\.runId), ["r2", "r3"])
        XCTAssertEqual(result.observations[0].manual, true)
        XCTAssertEqual(result.observations[0].tasks.map(\.title), ["Reply to vendor"])
        XCTAssertEqual(result.observations[1].envelope?.isCompleteEmpty, true)
        XCTAssertEqual(result.nextCursor, T3RoutineHistoryCursor(runId: "r3", ordinal: 3))
        XCTAssertEqual(calls().count, 2)
    }

    func testRaisesRunLimitFrom32To50AcrossPagesAndOnSinglePage() async throws {
        // Build 40 runs: run 1 (cursor), runs 2..39 (chat except run 5 & run 38), run 40 (scheduler).
        var items: [[String: Any]] = []
        var runs: [[String: Any]] = []
        for ordinal in 1...40 {
            let runId = "r\(ordinal)"
            runs.append(Self.runMeta(runId, ordinal: ordinal, status: "completed"))
            let pos = ordinal * 2 - 1
            if ordinal == 1 || ordinal == 5 || ordinal == 38 || ordinal == 40 {
                items.append(Self.promptItem(run: runId, pos: pos, seq: ordinal, trigger: "scheduled"))
                items.append(Self.assistantItem(run: runId, pos: pos + 1, itemId: "a\(ordinal)", text: "Report \(ordinal)"))
            } else {
                items.append(Self.chatPromptItem(run: runId, pos: pos, text: "Chat \(ordinal)"))
                items.append(Self.assistantItem(run: runId, pos: pos + 1, itemId: "a\(ordinal)", text: "Reply \(ordinal)"))
            }
        }

        // Case A: multi-page where page 1 has items 41..80 and page 2 has items 1..40.
        let fixtureBox = TestBox((items: items, runs: runs))
        let (multiClient, multiCleanup, multiCalls) = try makeTransportClient { args in
            let limit = args["runLimit"] as? Int ?? 32
            XCTAssertLessThanOrEqual(limit, 50)
            let data = fixtureBox.value
            let slicedRuns = Array(data.runs.suffix(limit))
            if args["beforePosition"] == nil {
                return Self.pagePayload(items: Array(data.items.suffix(40)), runs: slicedRuns, earlierPosition: 41)
            }
            return Self.pagePayload(items: Array(data.items.prefix(40)), runs: slicedRuns, earlierPosition: nil)
        }
        defer { multiCleanup() }

        let multiResult = try await multiClient.readRoutineHistory(
            for: routine,
            since: T3RoutineHistoryCursor(runId: "r1", ordinal: 1)
        )
        XCTAssertTrue(multiResult.isComplete)
        XCTAssertNil(multiResult.historyGap)
        XCTAssertEqual(multiResult.observations.map(\.runId), ["r5", "r38", "r40"])
        XCTAssertEqual(multiCalls().compactMap { $0["runLimit"] as? Int }, [32, 50])

        // Case B: single page (earlierPosition == nil) where 36 runs fit on one page -> triggers top refresh at 50.
        let singleBox = TestBox((items: Array(items.prefix(72)), runs: Array(runs.prefix(36))))
        let (singleClient, singleCleanup, singleCalls) = try makeTransportClient { args in
            let limit = args["runLimit"] as? Int ?? 32
            XCTAssertLessThanOrEqual(limit, 50)
            let data = singleBox.value
            return Self.pagePayload(items: data.items, runs: Array(data.runs.suffix(limit)), earlierPosition: nil)
        }
        defer { singleCleanup() }

        let singleResult = try await singleClient.readRoutineHistory(
            for: routine,
            since: T3RoutineHistoryCursor(runId: "r1", ordinal: 1)
        )
        XCTAssertTrue(singleResult.isComplete)
        XCTAssertNil(singleResult.historyGap)
        XCTAssertEqual(singleResult.observations.map(\.runId), ["r5"])
        XCTAssertEqual(singleCalls().compactMap { $0["runLimit"] as? Int }, [32, 50])
    }

    func testFirstImportLooksPastChatAtEdgeOfDefaultRunWindow() async throws {
        let (client, cleanup, calls) = try makeTransportClient { args in
            let limit = args["runLimit"] as? Int ?? 32
            let runs = (1...40).suffix(limit).map { (ordinal: Int) in Self.runMeta("r\(ordinal)", ordinal: ordinal, status: "completed") }
            if args["beforePosition"] == nil {
                return Self.pagePayload(items: [
                    Self.chatPromptItem(run: "r8", pos: 16, text: "Chat"),
                    Self.chatPromptItem(run: "r9", pos: 18, text: "Chat")
                ], runs: runs, earlierPosition: 16)
            }
            return Self.pagePayload(items: [
                Self.promptItem(run: "r7", pos: 14, seq: 7, trigger: "manual"),
                Self.assistantItem(run: "r7", pos: 15, itemId: "a7", text: "Report")
            ], runs: runs)
        }
        defer { cleanup() }
        let history = try await client.readRoutineHistory(for: routine)
        XCTAssertEqual(history.observations.map(\.runId), ["r7"])
        XCTAssertEqual(calls().compactMap { $0["runLimit"] as? Int }, [32, 50])
    }

    func testMissingAnswerOrPendingOlderMetadataBlocksLaterRunsUntilRetry() async throws {
        let phase = TestBox(0)
        let (client, cleanup, _) = try makeTransportClient { _ in
            var items = [
                Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "manual"),
                Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "scheduled"),
                Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Later")
            ]
            var runs = [Self.runMeta("r2", ordinal: 2, status: "completed")]
            if phase.value >= 1 { runs.append(Self.runMeta("r1", ordinal: 1, status: "completed")) }
            if phase.value >= 2 {
                items.append(Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: "Earlier",
                                                status: phase.value == 2 ? "running" : "completed"))
            }
            return Self.pagePayload(items: items, runs: runs)
        }
        defer { cleanup() }
        for step in 0...2 {
            phase.value = step
            let history = try await client.readRoutineHistory(for: routine)
            XCTAssertFalse(history.isComplete)
            XCTAssertNil(history.nextCursor)
            XCTAssertTrue(history.observations.isEmpty)
        }
        phase.value = 3
        let recovered = try await client.readRoutineHistory(for: routine)
        XCTAssertEqual(recovered.observations.map(\.runId), ["r1", "r2"])
    }

    func testMissingCursorMetadataIsRetryableAndDoesNotReportAnExpiredWindow() async throws {
        let (client, cleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(items: [
                Self.promptItem(run: "a", pos: 1, seq: 1, trigger: "manual"),
                Self.promptItem(run: "b", pos: 3, seq: 2, trigger: "manual"),
                Self.assistantItem(run: "b", pos: 4, itemId: "a2", text: "Later")
            ], runs: [Self.runMeta("b", ordinal: 2, status: "completed")])
        }
        defer { cleanup() }
        let cursor = T3RoutineHistoryCursor(runId: "a", ordinal: 1)
        let history = try await client.readRoutineHistory(for: routine, since: cursor)
        XCTAssertNil(history.historyGap)
        XCTAssertEqual(history.nextCursor, cursor)
        XCTAssertEqual(history.incompleteRead, .pendingMetadata(runId: "a"))
    }

    func testTaskImportRequiresExplicitLocalCompletedAnswer() async throws {
        for missing in ["sourceThreadId", "visibility", "status", "text"] {
            let (client, cleanup, _) = try makeTransportClient { _ in
                var answer = Self.assistantItem(run: "a", pos: 2, itemId: "a1", text: "Report")
                answer.removeValue(forKey: missing)
                return Self.pagePayload(items: [
                    Self.promptItem(run: "a", pos: 1, seq: 1, trigger: "manual"), answer
                ], runs: [Self.runMeta("a", ordinal: 1, status: "completed")])
            }
            defer { cleanup() }
            let history = try await client.readRoutineHistory(for: routine)
            XCTAssertTrue(history.observations.isEmpty)
            XCTAssertFalse(history.isComplete)
        }
    }

    func testDuplicateReceiptCannotEstablishTwoIndependentRuns() async throws {
        let (client, cleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(items: [
                Self.promptItem(run: "a", pos: 1, seq: 1, trigger: "manual"),
                Self.assistantItem(run: "a", pos: 2, itemId: "a1", text: "First"),
                Self.promptItem(run: "b", pos: 3, seq: 1, trigger: "manual"),
                Self.assistantItem(run: "b", pos: 4, itemId: "a2", text: "Duplicate")
            ], runs: [Self.runMeta("a", ordinal: 1, status: "completed"),
                      Self.runMeta("b", ordinal: 2, status: "completed")])
        }
        defer { cleanup() }
        let history = try await client.readRoutineHistory(for: routine)
        XCTAssertTrue(history.observations.isEmpty)
        XCTAssertTrue(history.recentRuns.isEmpty)
    }

    func testRecoversMultipleAnswersOver20000CharactersBeforeTrimmingOrDecoding() async throws {
        // Run 1: > 20,000 chars split right after trailing newlines before the ```vela-tasks fence.
        let prose1 = String(repeating: "A", count: 19_998)
        let full1 = prose1 + "\n\n```vela-tasks\n" + Self.jsonString([
            "version": 1,
            "coverage": "complete",
            "issues": [],
            "tasks": [[
                "source": "gmail",
                "threadId": "1111111111111111",
                "key": "1111111111111112:confirm_one",
                "title": "Confirm first long email"
            ]]
        ]) + "\n```"
        let r1Chunk1 = String(full1.prefix(20_000)) // ends with "\n\n" - must NOT be trimmed before concat!
        let r1Chunk2 = String(full1.dropFirst(20_000))

        // Run 2: > 40,000 chars across 3 chunks, split right inside the JSON payload.
        let prose2 = String(repeating: "B", count: 39_950)
        let full2 = prose2 + "\n\n```vela-tasks\n" + Self.jsonString([
            "version": 1,
            "coverage": "partial",
            "issues": ["Gmail rate limited older threads"],
            "tasks": [
                [
                    "source": "gmail",
                    "threadId": "1111111111111121",
                    "key": "1111111111111122:confirm_two",
                    "title": "Confirm second long email",
                    "action": "draft_reply"
                ],
                [
                    "source": "gmail",
                    "threadId": "1111111111111121",
                    "title": "Weak suggestion in second long email"
                ]
            ]
        ]) + "\n```"
        let r2Chunk1 = String(full2.prefix(20_000))
        let r2Chunk2 = String(full2.dropFirst(20_000).prefix(20_000))
        let r2Chunk3 = String(full2.dropFirst(40_000))

        let page = Self.pagePayload(
            items: [
                Self.promptItem(run: "r0", pos: 1, seq: 1, trigger: "scheduled"),
                Self.assistantItem(run: "r0", pos: 2, itemId: "a0", text: "Baseline"),
                Self.promptItem(run: "r1", pos: 3, seq: 2, trigger: "scheduled"),
                Self.assistantItem(run: "r1", pos: 4, itemId: "a1", text: r1Chunk1, textTruncated: true, nextTextOffset: 20_000),
                Self.promptItem(run: "r2", pos: 5, seq: 3, trigger: "manual"),
                Self.assistantItem(run: "r2", pos: 6, itemId: "a2", text: r2Chunk1, textTruncated: true, nextTextOffset: 20_000)
            ],
            runs: [
                Self.runMeta("r0", ordinal: 1, status: "completed"),
                Self.runMeta("r1", ordinal: 2, status: "completed"),
                Self.runMeta("r2", ordinal: 3, status: "completed")
            ]
        )

        let pageBox = TestBox(page)

        let (client, cleanup, calls) = try makeTransportClient { args in
            if let itemId = args["itemId"] as? String, let offset = args["textOffset"] as? Int {
                XCTAssertEqual(args["maxCharsPerItem"] as? Int, 20_000)
                switch (itemId, offset) {
                case ("a1", 20_000):
                    return Self.pagePayload(items: [
                        Self.assistantItem(run: "r1", pos: 4, itemId: "a1", text: r1Chunk2, textTruncated: false)
                    ], runs: [])
                case ("a2", 20_000):
                    return Self.pagePayload(items: [
                        Self.assistantItem(run: "r2", pos: 6, itemId: "a2", text: r2Chunk2, textTruncated: true, nextTextOffset: 40_000)
                    ], runs: [])
                case ("a2", 40_000):
                    return Self.pagePayload(items: [
                        Self.assistantItem(run: "r2", pos: 6, itemId: "a2", text: r2Chunk3, textTruncated: false)
                    ], runs: [])
                default:
                    XCTFail("Unexpected continuation request: \(args)")
                    return [:]
                }
            }
            return pageBox.value
        }
        defer { cleanup() }

        let result = try await client.readRoutineHistory(
            for: routine,
            since: T3RoutineHistoryCursor(runId: "r0", ordinal: 1)
        )
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.observations.map(\.runId), ["r1", "r2"])
        XCTAssertEqual(result.observations[0].presentationProse, prose1)
        XCTAssertEqual(result.observations[0].tasks.map(\.title), ["Confirm first long email"])
        XCTAssertEqual(result.observations[1].presentationProse, prose2)
        XCTAssertEqual(result.observations[1].coverage, .partial)
        XCTAssertEqual(result.observations[1].tasks.map(\.title), ["Confirm second long email"])
        XCTAssertEqual(result.observations[1].suggestions.map(\.title), ["Weak suggestion in second long email"])
        XCTAssertEqual(result.nextCursor, T3RoutineHistoryCursor(runId: "r2", ordinal: 3))
        XCTAssertEqual(calls().count, 4) // 1 history page + 1 chunk for r1 + 2 chunks for r2
    }

    func testRejectsMismatchedContinuationPagesForHistoryAndFullText() async throws {
        // 1. Mismatched beforePosition pagination page (wrong project, wrong thread,
        // non-decreasing boundary, and conflicting overlapping item).
        for badPage in [
            Self.pagePayload(items: [], runs: [], hasMore: true),
            Self.pagePayload(project: "foreign", thread: "checks", items: [], runs: []),
            Self.pagePayload(project: "project", thread: "foreign", items: [], runs: []),
            Self.pagePayload(items: [Self.promptItem(run: "r0", pos: 1, seq: 1, trigger: "scheduled")], runs: [], earlierPosition: 5),
            Self.pagePayload(items: [Self.chatPromptItem(run: "different-run", pos: 5, text: "Conflict")], runs: [], earlierPosition: nil)
        ] {
            let badBox = TestBox(badPage)
            let (client, cleanup, _) = try makeTransportClient { args in
                if args["beforePosition"] == nil {
                    return Self.pagePayload(
                        items: [Self.promptItem(run: "r2", pos: 5, seq: 2, trigger: "scheduled")],
                        runs: [Self.runMeta("r2", ordinal: 2, status: "completed")],
                        earlierPosition: 5
                    )
                }
                return badBox.value
            }
            defer { cleanup() }
            do {
                _ = try await client.readRoutineHistory(for: routine, since: T3RoutineHistoryCursor(runId: "r1", ordinal: 1))
                XCTFail("Accepted invalid continuation history page")
            } catch T3MCPError.invalidResponse {}
        }

        // 2. Direct fullText verification for project, thread, run, item, position, local/completed, and advancing offset.
        let truncatedMessage = T3ThreadMessage(
            itemId: "a2",
            role: "assistant_message",
            text: "Part 1",
            position: 4,
            runId: "r2",
            nextTextOffset: 6,
            textTruncated: true
        )
        let badContinuations: [[String: Any]] = [
            Self.pagePayload(project: "other", thread: "checks", items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Part 2")], runs: []),
            Self.pagePayload(project: "project", thread: "other", items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Part 2")], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "other-run", pos: 4, itemId: "a2", text: "Part 2")], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "r2", pos: 4, itemId: "other-item", text: "Part 2")], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "r2", pos: 99, itemId: "a2", text: "Part 2")], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Part 2", sourceThreadId: "other")], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Part 2", visibility: "inherited")], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Part 2", status: "running")], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Part 2", textTruncated: true, nextTextOffset: 6)], runs: []),
            Self.pagePayload(items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Part 2", textTruncated: true, nextTextOffset: 4)], runs: [])
        ]
        for bad in badContinuations {
            let badBox = TestBox(bad)
            let (client, cleanup, _) = try makeTransportClient { _ in badBox.value }
            defer { cleanup() }
            do {
                _ = try await client.fullText(of: truncatedMessage, threadId: "checks", projectId: "project", runId: "r2")
                XCTFail("fullText accepted mismatched continuation: \(bad)")
            } catch T3MCPError.invalidResponse {}
        }

        // 3. In readRoutineHistory, a mismatched continuation on r2 preserves r1, stops before r2,
        // does not emit r3, and remains retryable once the server returns a valid continuation.
        let mismatchFlag = TestBox(true)
        let pageBox = TestBox(Self.pagePayload(
            items: [
                Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: "Run 1 complete"),
                Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "scheduled"),
                Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Run 2 ", textTruncated: true, nextTextOffset: 6),
                Self.promptItem(run: "r3", pos: 5, seq: 3, trigger: "scheduled"),
                Self.assistantItem(run: "r3", pos: 6, itemId: "a3", text: "Run 3 complete")
            ],
            runs: [
                Self.runMeta("r1", ordinal: 1, status: "completed"),
                Self.runMeta("r2", ordinal: 2, status: "completed"),
                Self.runMeta("r3", ordinal: 3, status: "completed")
            ]
        ))
        let (client, cleanup, _) = try makeTransportClient { args in
            if args["itemId"] as? String == "a2" {
                return Self.pagePayload(
                    project: mismatchFlag.value ? "wrong-project" : "project",
                    items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "finished.")],
                    runs: []
                )
            }
            return pageBox.value
        }
        defer { cleanup() }

        let partial = try await client.readRoutineHistory(for: routine)
        XCTAssertFalse(partial.isComplete)
        XCTAssertEqual(partial.observations.map(\.runId), ["r1"])
        XCTAssertEqual(partial.nextCursor, T3RoutineHistoryCursor(runId: "r1", ordinal: 1))
        XCTAssertNil(partial.latestReportObservation)
        if case .incompleteMessage(let runId, let itemId, _) = partial.incompleteRead {
            XCTAssertEqual(runId, "r2")
            XCTAssertEqual(itemId, "a2")
        } else {
            XCTFail("Expected incompleteMessage on r2, got \(String(describing: partial.incompleteRead))")
        }

        mismatchFlag.value = false
        let retried = try await client.readRoutineHistory(for: routine, since: partial.nextCursor)
        XCTAssertTrue(retried.isComplete)
        XCTAssertEqual(retried.observations.map(\.runId), ["r2", "r3"])
        XCTAssertEqual(retried.observations[0].presentationProse, "Run 2 finished.")
        XCTAssertEqual(retried.nextCursor, T3RoutineHistoryCursor(runId: "r3", ordinal: 3))
    }

    func testMissingOffsetsAndTransportFailuresRemainRetryable() async throws {
        // Missing offset on chunk 1 stops before r2 and preserves r1.
        let flags = TestBox((missingOffset: true, failTransport: false))
        let (client, cleanup, _) = try makeTransportClient { args in
            let current = flags.value
            if args["itemId"] as? String == "a2" {
                if current.failTransport {
                    throw URLError(.timedOut)
                }
                return Self.pagePayload(
                    items: [Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "tail.")],
                    runs: []
                )
            }
            return Self.pagePayload(
                items: [
                    Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: "Run 1 ok"),
                    Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "scheduled"),
                    Self.assistantItem(
                        run: "r2",
                        pos: 4,
                        itemId: "a2",
                        text: "Head ",
                        textTruncated: true,
                        nextTextOffset: current.missingOffset ? nil : 5
                    )
                ],
                runs: [
                    Self.runMeta("r1", ordinal: 1, status: "completed"),
                    Self.runMeta("r2", ordinal: 2, status: "completed")
                ]
            )
        }
        defer { cleanup() }

        let first = try await client.readRoutineHistory(for: routine)
        XCTAssertEqual(first.observations.map(\.runId), ["r1"])
        XCTAssertEqual(first.nextCursor, T3RoutineHistoryCursor(runId: "r1", ordinal: 1))
        if case .incompleteMessage(let runId, let itemId, _) = first.incompleteRead {
            XCTAssertEqual(runId, "r2")
            XCTAssertEqual(itemId, "a2")
        } else {
            XCTFail("Expected incompleteMessage for missing offset")
        }

        // Now offset is present, but transport times out while fetching continuation -> transportFailure, still retryable.
        flags.value = (missingOffset: false, failTransport: true)
        let second = try await client.readRoutineHistory(for: routine, since: first.nextCursor)
        XCTAssertTrue(second.observations.isEmpty)
        XCTAssertEqual(second.nextCursor, first.nextCursor)
        if case .transportFailure(let runId, _) = second.incompleteRead {
            XCTAssertEqual(runId, "r2")
        } else {
            XCTFail("Expected transportFailure on continuation timeout")
        }

        // Retry succeeds cleanly.
        flags.value = (missingOffset: false, failTransport: false)
        let third = try await client.readRoutineHistory(for: routine, since: second.nextCursor)
        XCTAssertTrue(third.isComplete)
        XCTAssertEqual(third.observations.map(\.runId), ["r2"])
        XCTAssertEqual(third.observations[0].presentationProse, "Head tail.")
        XCTAssertEqual(third.nextCursor, T3RoutineHistoryCursor(runId: "r2", ordinal: 2))

        // Missing offset on chunk 2 also stops before that run and remains retryable.
        let (chunk2MissingClient, chunk2Cleanup, _) = try makeTransportClient { args in
            if args["itemId"] as? String == "a1" {
                return Self.pagePayload(
                    items: [Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: "Part 2", textTruncated: true, nextTextOffset: nil)],
                    runs: []
                )
            }
            return Self.pagePayload(
                items: [
                    Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: "Part 1 ", textTruncated: true, nextTextOffset: 7)
                ],
                runs: [Self.runMeta("r1", ordinal: 1, status: "completed")]
            )
        }
        defer { chunk2Cleanup() }
        let chunk2Result = try await chunk2MissingClient.readRoutineHistory(for: routine)
        XCTAssertTrue(chunk2Result.observations.isEmpty)
        XCTAssertNil(chunk2Result.nextCursor)
        if case .incompleteMessage(let runId, let itemId, _) = chunk2Result.incompleteRead {
            XCTAssertEqual(runId, "r1")
            XCTAssertEqual(itemId, "a1")
        } else {
            XCTFail("Expected incompleteMessage when chunk 2 omits nextTextOffset")
        }

        // Transport failure on a page fetch propagates the transport error.
        let (offlineClient, offlineCleanup, _) = try makeTransportClient { _ in
            throw URLError(.timedOut)
        }
        defer { offlineCleanup() }
        do {
            _ = try await offlineClient.readRoutineHistory(for: routine)
            XCTFail("Expected transport timeout to throw")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    func testNewerFailureMalformedEnvelopePendingMetadataAndUnfinishedRunNeverPresentOlderReportAsLatest() async throws {
        // 1. Newer failure after an earlier success: both processed, cursor advances, older report is NOT latest.
        let report1 = Self.envelopeReport(
            prose: "Earlier valid report",
            coverage: "complete",
            tasks: [[
                "source": "gmail",
                "threadId": "1111111111111131",
                "key": "1111111111111132:reply",
                "title": "Reply to sender"
            ]]
        )
        let (failedClient, failedCleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(
                items: [
                    Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: report1),
                    Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "scheduled"),
                    Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Partial failure text")
                ],
                runs: [
                    Self.runMeta("r1", ordinal: 1, status: "completed"),
                    Self.runMeta("r2", ordinal: 2, status: "failed")
                ]
            )
        }
        defer { failedCleanup() }

        let failedResult = try await failedClient.readRoutineHistory(for: routine)
        XCTAssertTrue(failedResult.isComplete)
        XCTAssertNil(failedResult.historyGap)
        XCTAssertEqual(failedResult.observations.map(\.runId), ["r1", "r2"])
        XCTAssertFalse(failedResult.observations[0].isLatestRun)
        XCTAssertTrue(failedResult.observations[0].isPreviousReport)
        XCTAssertTrue(failedResult.observations[1].isLatestRun)
        XCTAssertTrue(failedResult.observations[1].isFailedRun)
        XCTAssertEqual(failedResult.observations[1].outcome, .failed(status: "failed"))
        XCTAssertNil(failedResult.observations[1].presentationProse)
        XCTAssertEqual(failedResult.latestRunId, "r2")
        XCTAssertEqual(failedResult.latestObservation?.runId, "r2")
        XCTAssertNil(failedResult.latestReportObservation)
        XCTAssertEqual(failedResult.nextCursor, T3RoutineHistoryCursor(runId: "r2", ordinal: 2))

        // 2. Fully-read malformed envelope & failed run do not block later valid runs.
        let malformedReport = "Human summary before broken block.\n\n```vela-tasks\n{\"version\": 1, invalid\n```"
        let (mixedClient, mixedCleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(
                items: [
                    Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: malformedReport),
                    Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "scheduled"),
                    Self.promptItem(run: "r3", pos: 4, seq: 3, trigger: "manual"),
                    Self.assistantItem(run: "r3", pos: 5, itemId: "a3", text: report1)
                ],
                runs: [
                    Self.runMeta("r1", ordinal: 1, status: "completed"),
                    Self.runMeta("r2", ordinal: 2, status: "cancelled"),
                    Self.runMeta("r3", ordinal: 3, status: "succeeded")
                ]
            )
        }
        defer { mixedCleanup() }

        let mixedResult = try await mixedClient.readRoutineHistory(for: routine)
        XCTAssertTrue(mixedResult.isComplete)
        XCTAssertEqual(mixedResult.observations.map(\.runId), ["r1", "r2", "r3"])
        XCTAssertEqual(mixedResult.observations[0].outcome, .malformedEnvelope(.malformedJSON))
        XCTAssertEqual(mixedResult.observations[0].extractionFailure, .malformedJSON)
        XCTAssertEqual(mixedResult.observations[0].presentationProse, "Human summary before broken block.")
        XCTAssertEqual(mixedResult.observations[1].outcome, .failed(status: "cancelled"))
        XCTAssertEqual(mixedResult.observations[2].tasks.count, 1)
        XCTAssertEqual(mixedResult.latestReportObservation?.runId, "r3")

        // 3. Pending metadata stops before the unresolved run and never presents older report as latest.
        let includeMetadata = TestBox(false)
        let (pendingClient, pendingCleanup, _) = try makeTransportClient { _ in
            var runs = [Self.runMeta("r1", ordinal: 1, status: "completed")]
            if includeMetadata.value {
                runs.append(Self.runMeta("r2", ordinal: 2, status: "completed"))
            }
            return Self.pagePayload(
                items: [
                    Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: report1),
                    Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "scheduled"),
                    Self.assistantItem(run: "r2", pos: 4, itemId: "a2", text: "Fresh report")
                ],
                runs: runs
            )
        }
        defer { pendingCleanup() }

        let pendingResult = try await pendingClient.readRoutineHistory(for: routine)
        XCTAssertFalse(pendingResult.isComplete)
        XCTAssertNil(pendingResult.historyGap)
        XCTAssertEqual(pendingResult.incompleteRead, .pendingMetadata(runId: "r2"))
        XCTAssertEqual(pendingResult.observations.map(\.runId), ["r1"])
        XCTAssertFalse(pendingResult.observations[0].isLatestRun)
        XCTAssertNil(pendingResult.latestReportObservation)
        XCTAssertEqual(pendingResult.nextCursor, T3RoutineHistoryCursor(runId: "r1", ordinal: 1))

        includeMetadata.value = true
        let resolvedPending = try await pendingClient.readRoutineHistory(for: routine, since: pendingResult.nextCursor)
        XCTAssertTrue(resolvedPending.isComplete)
        XCTAssertEqual(resolvedPending.observations.map(\.runId), ["r2"])
        XCTAssertEqual(resolvedPending.latestReportObservation?.presentationProse, "Fresh report")

        // 4. Unfinished run stops before running turn and never presents older report as latest.
        let (runningClient, runningCleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(
                items: [
                    Self.promptItem(run: "r1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "r1", pos: 2, itemId: "a1", text: report1),
                    Self.promptItem(run: "r2", pos: 3, seq: 2, trigger: "manual")
                ],
                runs: [
                    Self.runMeta("r1", ordinal: 1, status: "completed"),
                    Self.runMeta("r2", ordinal: 2, status: "running")
                ]
            )
        }
        defer { runningCleanup() }

        let runningResult = try await runningClient.readRoutineHistory(for: routine)
        XCTAssertEqual(runningResult.incompleteRead, .unfinishedRun(runId: "r2", status: "running"))
        XCTAssertEqual(runningResult.observations.map(\.runId), ["r1"])
        XCTAssertFalse(runningResult.observations[0].isLatestRun)
        XCTAssertNil(runningResult.latestReportObservation)
        XCTAssertEqual(runningResult.nextCursor, T3RoutineHistoryCursor(runId: "r1", ordinal: 1))
    }

    func testExpiredMetadataReportsHistoryGapAndProcessesNewerVerifiedWindow() async throws {
        // Cursor is r5 (ordinal 5), but thread now has 60 runs so even at runLimit 50 only ordinals 11..60 exist.
        // Expired scheduler prompt r9 is still visible on page 2, while r20 and r58 are independently verified.
        let report58 = Self.envelopeReport(
            prose: "Latest check in new window.",
            coverage: "complete",
            tasks: [[
                "source": "gmail",
                "threadId": "1111111111111158",
                "key": "1111111111111159:confirm_new_window",
                "title": "Confirm item in new window"
            ]]
        )

        let recent50Runs: [[String: Any]] = (11...60).map { (ordinal: Int) in
            Self.runMeta("r\(ordinal)", ordinal: ordinal, status: "completed")
        }
        let page1Items: [[String: Any]] = [
            Self.chatPromptItem(run: "r40", pos: 80, text: "Chat 40"),
            Self.assistantItem(run: "r40", pos: 81, itemId: "a40", text: "Reply 40"),
            Self.promptItem(run: "r58", pos: 115, seq: 58, trigger: "scheduled"),
            Self.assistantItem(run: "r58", pos: 116, itemId: "a58", text: report58)
        ]
        let page2Items: [[String: Any]] = [
            // Expired prompt r9 (pos 17) is strictly older than oldest known run r11 (pos 21).
            Self.promptItem(run: "r9", pos: 17, seq: 9, trigger: "scheduled"),
            Self.assistantItem(run: "r9", pos: 18, itemId: "a9", text: "Expired report"),
            Self.chatPromptItem(run: "r11", pos: 21, text: "Chat 11"),
            Self.assistantItem(run: "r11", pos: 22, itemId: "a11", text: "Reply 11"),
            Self.promptItem(run: "r20", pos: 39, seq: 20, trigger: "manual"),
            Self.assistantItem(run: "r20", pos: 40, itemId: "a20", text: "Manual report 20")
        ]

        let gapFixture = TestBox((recent50Runs, page1Items, page2Items))
        let (client, cleanup, calls) = try makeTransportClient { args in
            let limit = args["runLimit"] as? Int ?? 32
            XCTAssertLessThanOrEqual(limit, 50)
            let data = gapFixture.value
            let runsSlice = Array(data.0.suffix(limit))
            if args["beforePosition"] == nil {
                return Self.pagePayload(items: data.1, runs: runsSlice, earlierPosition: 80, runCount: 60)
            }
            return Self.pagePayload(items: data.2, runs: runsSlice, earlierPosition: 17, runCount: 60)
        }
        defer { cleanup() }

        let oldCursor = T3RoutineHistoryCursor(runId: "r5", ordinal: 5)
        let result = try await client.readRoutineHistory(for: routine, since: oldCursor)
        XCTAssertTrue(result.isComplete, "Expired prompts older than recentRuns must not trigger pendingMetadata")
        XCTAssertTrue(result.hasHistoryGap)
        XCTAssertEqual(
            result.historyGap,
            T3RoutineHistoryGap(missingCursor: oldCursor, earliestAvailableRunId: "r11", earliestAvailableOrdinal: 11)
        )
        XCTAssertEqual(result.observations.map(\.runId), ["r20", "r58"])
        XCTAssertEqual(result.observations[0].ordinal, 20)
        XCTAssertEqual(result.observations[0].manual, true)
        XCTAssertEqual(result.observations[1].ordinal, 58)
        XCTAssertEqual(result.observations[1].tasks.map(\.title), ["Confirm item in new window"])
        XCTAssertEqual(result.nextCursor, T3RoutineHistoryCursor(runId: "r58", ordinal: 58))
        XCTAssertEqual(calls().compactMap { $0["runLimit"] as? Int }, [32, 50])
    }

    func testParseThreadDetailDecodesHasMoreAndUnambiguousRunOrdinals() {
        let payload: [String: Any] = [
            "thread": ["threadId": "checks", "projectId": "project"],
            "hasMore": true,
            "earlierPosition": 12,
            "items": [
                ["itemId": "i1", "position": 12, "runId": "r1", "type": "assistant_message", "text": "Hello", "nextTextOffset": 5]
            ],
            "recentRuns": [
                ["runId": "r1", "ordinal": 3, "status": "completed"],
                ["runId": "r-dup", "ordinal": 4, "status": "completed"],
                ["runId": "r-dup", "ordinal": 4, "status": "completed"],
                ["runId": "r-bool", "ordinal": true, "status": "completed"]
            ]
        ]
        let detail = T3MCPClient.parseThreadDetail(threadId: "checks", dict: payload)
        XCTAssertEqual(detail.hasMore, true)
        XCTAssertEqual(detail.earlierPosition, 12)
        XCTAssertEqual(detail.runOrdinals, ["r1": 3])
        XCTAssertEqual(detail.messages.first?.itemId, "i1")
        XCTAssertEqual(detail.messages.first?.nextTextOffset, 5)
    }

    func testReadRoutineHistoryPreservesRecentRunsWhenCursorIsCurrentAndSharesPageSessionAcrossRoutines() async throws {
        let routineA = T3ScheduledRoutine(
            id: "sched-a", title: "Routine A", prompt: nil, enabled: true,
            schedule: .init(type: .interval), projectId: "project", boundThreadId: "shared"
        )
        let routineB = T3ScheduledRoutine(
            id: "sched-b", title: "Routine B", prompt: nil, enabled: true,
            schedule: .init(type: .interval), projectId: "project", boundThreadId: "shared"
        )

        let reportA = Self.envelopeReport(
            prose: "Ordinary briefing for routine A.",
            coverage: "complete",
            tasks: [[
                "source": "gmail",
                "threadId": "11111111111111d1",
                "key": "11111111111111d2:confirm_a",
                "title": "Confirm A",
                "revision": "11111111111111d2"
            ]]
        )
        let items: [[String: Any]] = [
            Self.promptItem(run: "ra-1", pos: 1, scheduleID: "sched-a", seq: 1, trigger: "scheduled", sourceThreadId: "shared"),
            Self.assistantItem(run: "ra-1", pos: 2, itemId: "aa-1", text: reportA, sourceThreadId: "shared"),
            Self.promptItem(run: "rb-1", pos: 3, scheduleID: "sched-b", seq: 1, trigger: "manual", sourceThreadId: "shared"),
            Self.assistantItem(run: "rb-1", pos: 4, itemId: "ab-1", text: "Plain prose briefing for routine B.", sourceThreadId: "shared")
        ]
        let runs: [[String: Any]] = [
            Self.runMeta("ra-1", ordinal: 1, status: "completed", startedAt: "2026-12-20T07:00:00Z", completedAt: "2026-12-20T07:01:00Z"),
            Self.runMeta("rb-1", ordinal: 2, status: "completed", startedAt: "2026-12-20T08:00:00Z", completedAt: "2026-12-20T08:01:00Z")
        ]

        let payloadBox = TestBox<(items: [[String: Any]], runs: [[String: Any]])>((items, runs))

        let (client, cleanup, calls) = try makeTransportClient { _ in
            payloadBox.withLock { Self.pagePayload(project: "project", thread: "shared", items: $0.items, runs: $0.runs) }
        }
        defer { cleanup() }

        let session = T3RoutineHistoryPageSession()
        async let firstA = client.readRoutineHistory(for: routineA, since: nil, pageSession: session)
        async let firstB = client.readRoutineHistory(for: routineB, since: nil, pageSession: session)
        let (resA, resB) = try await (firstA, firstB)

        XCTAssertEqual(calls().count, 1, "Shared page session must coalesce concurrent reads of the same page")
        XCTAssertEqual(resA.observations.map(\.runId), ["ra-1"])
        XCTAssertEqual(resA.recentRuns.map(\.id), ["ra-1"])
        XCTAssertEqual(resA.recentRuns.first?.report, reportA)
        XCTAssertEqual(resB.observations.map(\.runId), ["rb-1"])
        XCTAssertEqual(resB.recentRuns.map(\.id), ["rb-1"])
        XCTAssertEqual(resB.recentRuns.first?.report, "Plain prose briefing for routine B.")

        let (otherClient, cleanupOther, _) = try makeTransportClient { _ in
            XCTFail("Should reject cross-connection session reuse before fetching")
            return [:]
        }
        defer { cleanupOther() }
        do {
            _ = try await otherClient.readRoutineHistory(for: routineA, pageSession: session)
            XCTFail("A different client must never receive the first client's cached reports")
        } catch T3MCPError.invalidResponse {}

        // Reading again when cursor is already current still returns prior ordinary reports in recentRuns.
        let currentA = try await client.readRoutineHistory(for: routineA, since: resA.nextCursor)
        XCTAssertTrue(currentA.observations.isEmpty)
        XCTAssertEqual(currentA.nextCursor, resA.nextCursor)
        XCTAssertEqual(currentA.recentRuns.map(\.id), ["ra-1"])
        XCTAssertEqual(currentA.recentRuns.first?.report, reportA)
    }

    func testLatestTurnDetectsCleanRunVsManualFollowUpAndFailures() async throws {
        // 1. Clean prose-only latest turn with no subsequent local messages.
        let (cleanClient, cleanCleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(
                items: [
                    Self.promptItem(run: "run-1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "run-1", pos: 2, itemId: "a1", text: "Everything is quiet.")
                ],
                runs: [Self.runMeta("run-1", ordinal: 1, status: "completed")]
            )
        }
        defer { cleanCleanup() }
        let cleanResult = try await cleanClient.readRoutineHistory(for: routine)
        XCTAssertEqual(
            cleanResult.latestTurn,
            T3RoutineLatestTurnSummary(runId: "run-1", ordinal: 1, isCleanTerminalSuccess: true, isThreadLatestTurn: true)
        )

        // 2. Manual follow-up turn after scheduler run marks isThreadLatestTurn = false.
        let (manualClient, manualCleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(
                items: [
                    Self.promptItem(run: "run-1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "run-1", pos: 2, itemId: "a1", text: "Report"),
                    Self.chatPromptItem(run: "run-2", pos: 3, text: "Tell me more"),
                    Self.assistantItem(run: "run-2", pos: 4, itemId: "a2", text: "Details")
                ],
                runs: [
                    Self.runMeta("run-1", ordinal: 1, status: "completed"),
                    Self.runMeta("run-2", ordinal: 2, status: "completed")
                ]
            )
        }
        defer { manualCleanup() }
        let manualResult = try await manualClient.readRoutineHistory(for: routine)
        XCTAssertEqual(manualResult.latestTurn?.runId, "run-1")
        XCTAssertEqual(manualResult.latestTurn?.isCleanTerminalSuccess, true)
        XCTAssertEqual(manualResult.latestTurn?.isThreadLatestTurn, false)

        // 3. Queued manual user message without a runId after the scheduler turn also blocks.
        let (queuedClient, queuedCleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(
                items: [
                    Self.promptItem(run: "run-1", pos: 1, seq: 1, trigger: "scheduled"),
                    Self.assistantItem(run: "run-1", pos: 2, itemId: "a1", text: "Report"),
                    [
                        "itemId": "c-queued-3",
                        "position": 3,
                        "type": "user_message",
                        "status": "completed",
                        "sourceThreadId": "checks",
                        "visibility": "local",
                        "messageId": "chat-queued",
                        "text": "Wait a moment"
                    ]
                ],
                runs: [Self.runMeta("run-1", ordinal: 1, status: "completed")]
            )
        }
        defer { queuedCleanup() }
        let queuedResult = try await queuedClient.readRoutineHistory(for: routine)
        XCTAssertEqual(queuedResult.latestTurn?.isThreadLatestTurn, false)

        // 4. Failed latest scheduler run marks isCleanTerminalSuccess = false.
        let (failedClient, failedCleanup, _) = try makeTransportClient { _ in
            Self.pagePayload(
                items: [Self.promptItem(run: "run-3", pos: 1, seq: 3, trigger: "scheduled")],
                runs: [Self.runMeta("run-3", ordinal: 3, status: "failed")]
            )
        }
        defer { failedCleanup() }
        let failedResult = try await failedClient.readRoutineHistory(for: routine)
        XCTAssertEqual(failedResult.latestTurn?.runId, "run-3")
        XCTAssertEqual(failedResult.latestTurn?.isCleanTerminalSuccess, false)
    }

    // MARK: - Helpers & MCP Transport Fixture

    private func read(_ items: [[String: Any]], _ runs: [[String: String]], project: String = "project",
                      thread: String = "checks", target: T3ScheduledRoutine? = nil) async throws -> [T3RoutineRun] {
        let page: [String: Any] = [
            "thread": ["threadId": thread, "projectId": project, "title": routine.title],
            "items": items, "recentRuns": runs, "hasMore": true
        ]
        return try T3MCPClient.decodeRoutineHistory(page, routine: target ?? routine)
    }

    private func makeTransportClient(
        handler: @escaping @Sendable ([String: Any]) throws -> [String: Any]
    ) throws -> (T3MCPClient, () -> Void, @Sendable () -> [[String: Any]]) {
        let host = "routine-history-\(UUID().uuidString.lowercased()).invalid"
        RoutineHistoryTransport.register(host: host, handler: handler)
        let server = T3InstanceConfig(
            name: "Fixture",
            baseURLString: "https://\(host)/mcp",
            authMode: .bearerToken
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutineHistoryTransport.self]
        let session = URLSession(configuration: config)
        let auth = T3OAuthClient(secretStore: InMemorySecretStore(), session: session)
        try auth.saveBearerToken("fixture-token", for: server.id)
        let client = T3MCPClient(instance: server, oauthClient: auth, session: session)
        let cleanup = {
            session.invalidateAndCancel()
            RoutineHistoryTransport.unregister(host: host)
        }
        let calls: @Sendable () -> [[String: Any]] = {
            RoutineHistoryTransport.recordedArguments(forHost: host)
        }
        return (client, cleanup, calls)
    }

    private static func promptItem(
        run: String,
        pos: Int,
        scheduleID: String = "schedule",
        seq: Int,
        trigger: String,
        sourceThreadId: String = "checks",
        visibility: String = "local",
        status: String = "completed"
    ) -> [String: Any] {
        let receipt = "scheduled-task-message:\(scheduleID):\(seq):\(trigger)"
        return [
            "itemId": "p-\(run)-\(pos)",
            "position": pos,
            "runId": run,
            "type": "user_message",
            "status": status,
            "sourceThreadId": sourceThreadId,
            "visibility": visibility,
            "messageId": receipt,
            "text": "Run routine"
        ]
    }

    private static func chatPromptItem(run: String, pos: Int, text: String) -> [String: Any] {
        [
            "itemId": "c-\(run)-\(pos)",
            "position": pos,
            "runId": run,
            "type": "user_message",
            "status": "completed",
            "sourceThreadId": "checks",
            "visibility": "local",
            "messageId": "chat-\(pos)",
            "text": text
        ]
    }

    private static func assistantItem(
        run: String,
        pos: Int,
        itemId: String,
        text: String,
        sourceThreadId: String = "checks",
        visibility: String = "local",
        status: String = "completed",
        textTruncated: Bool? = nil,
        nextTextOffset: Int? = nil
    ) -> [String: Any] {
        var row: [String: Any] = [
            "itemId": itemId,
            "position": pos,
            "runId": run,
            "type": "assistant_message",
            "status": status,
            "sourceThreadId": sourceThreadId,
            "visibility": visibility,
            "text": text
        ]
        if let textTruncated { row["textTruncated"] = textTruncated }
        if let nextTextOffset { row["nextTextOffset"] = nextTextOffset }
        return row
    }

    private static func runMeta(
        _ runId: String,
        ordinal: Int?,
        status: String,
        startedAt: String? = nil,
        completedAt: String? = nil
    ) -> [String: Any] {
        var row: [String: Any] = ["runId": runId, "status": status]
        if let ordinal { row["ordinal"] = ordinal }
        if let startedAt { row["startedAt"] = startedAt }
        if let completedAt { row["completedAt"] = completedAt }
        return row
    }

    private static func pagePayload(
        project: String = "project",
        thread: String = "checks",
        items: [[String: Any]],
        runs: [[String: Any]],
        earlierPosition: Int? = nil,
        hasMore: Bool? = nil,
        runCount: Int? = nil
    ) -> [String: Any] {
        var threadMeta: [String: Any] = [
            "threadId": thread,
            "projectId": project,
            "title": "Shared title"
        ]
        if let runCount { threadMeta["runCount"] = runCount }
        var page: [String: Any] = [
            "thread": threadMeta,
            "view": "messages",
            "items": items,
            "recentRuns": runs
        ]
        if let earlierPosition { page["earlierPosition"] = earlierPosition }
        if let hasMore { page["hasMore"] = hasMore }
        return page
    }

    private static func envelopeReport(
        prose: String,
        coverage: String,
        issues: [String] = [],
        tasks: [[String: Any]]
    ) -> String {
        let json = jsonString([
            "version": 1,
            "coverage": coverage,
            "issues": issues,
            "tasks": tasks
        ])
        return "\(prose)\n\n```vela-tasks\n\(json)\n```"
    }

    private static func jsonString(_ object: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

private final class TestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }
    }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

private final class RoutineHistoryTransport: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable ([String: Any]) throws -> [String: Any]] = [:]
    nonisolated(unsafe) private static var argsByHost: [String: [[String: Any]]] = [:]

    static func register(host: String, handler: @escaping @Sendable ([String: Any]) throws -> [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        handlers[host] = handler
        argsByHost[host] = []
    }

    static func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        handlers.removeValue(forKey: host)
        argsByHost.removeValue(forKey: host)
    }

    static func recordedArguments(forHost host: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return argsByHost[host] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        lock.lock()
        defer { lock.unlock() }
        return handlers[host] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            guard let url = request.url, let host = url.host else {
                throw URLError(.badURL)
            }
            let raw: Any
            if let body = request.httpBody {
                raw = try JSONSerialization.jsonObject(with: body)
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                raw = try JSONSerialization.jsonObject(with: stream)
            } else {
                throw URLError(.cannotParseResponse)
            }
            guard let body = raw as? [String: Any] else {
                throw URLError(.cannotParseResponse)
            }
            let method = body["method"] as? String ?? ""
            var responseBody: [String: Any] = ["jsonrpc": "2.0"]
            if let id = body["id"] { responseBody["id"] = id }

            if method == "initialize" {
                responseBody["result"] = ["protocolVersion": "2025-03-26", "capabilities": [:]]
            } else if method == "notifications/initialized" {
                responseBody = [:]
            } else if method == "tools/call",
                      let params = body["params"] as? [String: Any],
                      params["name"] as? String == "t3_thread_read" {
                let args = params["arguments"] as? [String: Any] ?? [:]
                let handler: (@Sendable ([String: Any]) throws -> [String: Any])? = {
                    Self.lock.lock()
                    defer { Self.lock.unlock() }
                    Self.argsByHost[host, default: []].append(args)
                    return Self.handlers[host]
                }()
                guard let handler else { throw URLError(.cannotFindHost) }
                let structured = try handler(args)
                responseBody["result"] = ["structuredContent": structured]
            } else {
                throw URLError(.unsupportedURL)
            }

            let data = try JSONSerialization.data(withJSONObject: responseBody)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "history-fixture"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
