import Foundation
import XCTest
@testable import VelaCore

final class RoutineTaskReducerTests: XCTestCase {
    private let serverID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private lazy var scope = RoutineTaskScope(serverId: serverID, accountId: "acct-local-1", projectId: "proj-assistant")
    private var baseDate: Date { parseInstant("2026-12-21T08:00:00Z") }

    // MARK: - 1. Friday Moving to Wednesday (Before & After Handoff)

    func testFridayMovingToWednesdayBeforeAndAfterHandoffTable() throws {
        enum Scenario: String, CaseIterable {
            case beforeHandoffWhileOpen
            case beforeHandoffAfterLocalSettle
            case beforeHandoffWithStagedDraft
            case afterHandoffWhileInThread
            case afterHandoffAfterThreadSettle
            case afterHandoffAfterConfirmedSettle
        }

        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let friday = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-25"))
        let wednesday = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-23T17:00:00+02:00"))
        let identity = RoutineTaskIdentity(
            scope: scope, mailboxScope: .routine("routine-email"),
            threadId: "11111111111111d1", obligationKey: key
        )

        for scenario in Scenario.allCases {
            var state = RoutineTaskReducerState(scope: scope)
            let run1 = makeObservation(
                routineId: "routine-email", runId: "run-1", ordinal: 1, promptPosition: 1,
                startedAt: "2026-12-21T08:00:00Z", completedAt: "2026-12-21T08:01:00Z",
                tasks: [makeFinding(key: key, title: "Confirm the booking with Alex", summary: "Reply by Friday.", dueAt: friday, revision: "11111111111111d2", action: .draftReply)]
            )
            RoutineTaskReducer.apply(.observeRun(run1, observedAt: baseDate), to: &state)
            XCTAssertEqual(state.openBadgeCount, 1, scenario.rawValue)

            switch scenario {
            case .beforeHandoffWhileOpen:
                break
            case .beforeHandoffAfterLocalSettle:
                RoutineTaskReducer.apply(.settle(identity: identity, displayedVersion: 1, at: baseDate.addingTimeInterval(60)), to: &state)
                XCTAssertEqual(state.task(for: identity)?.section, .settled, scenario.rawValue)
                XCTAssertEqual(state.openBadgeCount, 0, scenario.rawValue)
            case .beforeHandoffWithStagedDraft:
                RoutineTaskReducer.apply(.stageDraft(identity: identity, version: 1), to: &state)
                XCTAssertEqual(state.task(for: identity)?.section, .open, scenario.rawValue)
                XCTAssertEqual(state.task(for: identity)?.hasDraft, true, scenario.rawValue)
                XCTAssertEqual(state.task(for: identity)?.hasStaleDraft, false, scenario.rawValue)
            case .afterHandoffWhileInThread:
                RoutineTaskReducer.apply(.confirmThreadLaunch(identity: identity, threadId: "chat-alex-1", submittedVersion: 1, at: baseDate.addingTimeInterval(60)), to: &state)
                XCTAssertEqual(state.task(for: identity)?.section, .inThread, scenario.rawValue)
                XCTAssertEqual(state.openBadgeCount, 0, scenario.rawValue)
            case .afterHandoffAfterThreadSettle:
                RoutineTaskReducer.apply(.confirmThreadLaunch(identity: identity, threadId: "chat-alex-1", submittedVersion: 1, at: baseDate.addingTimeInterval(60)), to: &state)
                RoutineTaskReducer.apply(.observeLinkedThreadStatus(
                    identity: identity,
                    update: .verified(.init(projectId: scope.projectId, threadId: "chat-alex-1", settled: false)),
                    at: baseDate.addingTimeInterval(90)
                ), to: &state)
                RoutineTaskReducer.apply(
                    .observeLinkedThreadStatus(
                        identity: identity,
                        update: .verified(.init(projectId: scope.projectId, threadId: "chat-alex-1", settled: true, settledAt: "2026-12-21T09:00:00Z")),
                        at: baseDate.addingTimeInterval(120)
                    ),
                    to: &state
                )
                XCTAssertEqual(state.task(for: identity)?.section, .settled, scenario.rawValue)
                XCTAssertEqual(state.openBadgeCount, 0, scenario.rawValue)
            case .afterHandoffAfterConfirmedSettle:
                RoutineTaskReducer.apply(.confirmThreadLaunch(identity: identity, threadId: "chat-alex-1", submittedVersion: 1, at: baseDate.addingTimeInterval(60)), to: &state)
                RoutineTaskReducer.apply(
                    .confirmThreadSettle(
                        identity: identity, projectId: scope.projectId, threadId: "chat-alex-1",
                        settledAt: "2026-12-21T09:00:00Z", expectedHandledVersion: 1, at: baseDate.addingTimeInterval(120)
                    ),
                    to: &state
                )
                XCTAssertEqual(state.task(for: identity)?.section, .settled, scenario.rawValue)
            }

            // Run 2: Alex moves Friday -> Wednesday 17:00 (+02:00) with new revision.
            let run2 = makeObservation(
                routineId: "routine-email", runId: "run-2", ordinal: 2, promptPosition: 3,
                startedAt: "2026-12-21T10:00:00Z", completedAt: "2026-12-21T10:01:00Z",
                tasks: [makeFinding(key: key, title: "Confirm the booking with Alex", summary: "Moved from Friday to Wednesday at 17:00.", dueAt: wednesday, revision: "222222221122", action: .draftReply)]
            )
            RoutineTaskReducer.apply(.observeRun(run2, observedAt: baseDate.addingTimeInterval(3600)), to: &state)

            let updated = try XCTUnwrap(state.task(for: identity), scenario.rawValue)
            XCTAssertEqual(updated.triageState, .open, scenario.rawValue)
            XCTAssertEqual(updated.section, .open, scenario.rawValue)
            XCTAssertEqual(updated.version, 2, scenario.rawValue)
            XCTAssertTrue(updated.isUpdated, scenario.rawValue)
            XCTAssertEqual(updated.dueAt, wednesday, scenario.rawValue)
            XCTAssertEqual(updated.sourceRevision, "222222221122", scenario.rawValue)
            XCTAssertEqual(state.openBadgeCount, 1, scenario.rawValue)

            switch scenario {
            case .beforeHandoffWhileOpen:
                XCTAssertNil(updated.linkedThreadId)
                XCTAssertNil(updated.acknowledgedVersion)
            case .beforeHandoffAfterLocalSettle:
                XCTAssertNil(updated.linkedThreadId)
                XCTAssertEqual(updated.acknowledgedVersion, 1)
            case .beforeHandoffWithStagedDraft:
                XCTAssertNil(updated.linkedThreadId)
                XCTAssertEqual(updated.draftVersion, 1)
                XCTAssertTrue(updated.hasStaleDraft)
            case .afterHandoffWhileInThread, .afterHandoffAfterThreadSettle, .afterHandoffAfterConfirmedSettle:
                XCTAssertEqual(updated.linkedThreadId, "chat-alex-1", scenario.rawValue)
                XCTAssertFalse(updated.hasActiveHandling, scenario.rawValue)

                let passive = RoutineTaskReducer.apply(
                    .observeLinkedThreadStatus(
                        identity: identity,
                        update: .verified(.init(projectId: scope.projectId, threadId: "chat-alex-1", settled: true, settledAt: "2026-12-21T09:00:00Z")),
                        at: baseDate.addingTimeInterval(4000)
                    ),
                    to: &state
                )
                XCTAssertEqual(passive, .ignored(.staleThreadSnapshot), scenario.rawValue)

                let confirmed = RoutineTaskReducer.apply(
                    .confirmThreadSettle(
                        identity: identity, projectId: scope.projectId, threadId: "chat-alex-1",
                        settledAt: "2026-12-21T09:00:00Z", expectedHandledVersion: 1, at: baseDate.addingTimeInterval(4100)
                    ),
                    to: &state
                )
                XCTAssertEqual(confirmed, .ignored(.notActivelyHandled), scenario.rawValue)

                let afterStale = try XCTUnwrap(state.task(for: identity))
                XCTAssertEqual(afterStale.triageState, .open, scenario.rawValue)
                XCTAssertEqual(afterStale.section, .open, scenario.rawValue)
                XCTAssertTrue(afterStale.isUpdated, scenario.rawValue)
                XCTAssertEqual(afterStale.linkedThreadId, "chat-alex-1", scenario.rawValue)
                XCTAssertEqual(state.openBadgeCount, 1, scenario.rawValue)
            }
        }
    }

    // MARK: - 2. Revision Baseline, Optional Preservation, Equivalent Offsets & Date Semantics

    func testMaterialChangeAndEquivalentOffsetsTable() throws {
        struct Case {
            let name: String
            let initialDue: String?; let initialRev: String?; let initialSummary: String?
            let nextDue: String?; let nextRev: String?; let nextTitle: String; let nextSummary: String?
            let nextDropped: [RoutineTaskDroppedField]
            let expectMaterialChange: Bool
            let expectedDue: String?; let expectedRev: String?; let expectedSummary: String?
        }

        let cases: [Case] = [
            .init(name: "Equivalent UTC offset", initialDue: "2026-12-23T17:00:00+02:00", initialRev: "msg-1", initialSummary: "Due Wed",
                  nextDue: "2026-12-23T15:00:00Z", nextRev: "msg-1", nextTitle: "Refreshed title", nextSummary: "Refreshed summary", nextDropped: [],
                  expectMaterialChange: false, expectedDue: "2026-12-23T15:00:00Z", expectedRev: "msg-1", expectedSummary: "Refreshed summary"),
            .init(name: "Equivalent negative offset", initialDue: "2026-12-23T17:00:00+02:00", initialRev: "msg-1", initialSummary: nil,
                  nextDue: "2026-12-23T10:00:00-05:00", nextRev: "msg-1", nextTitle: "Booking", nextSummary: nil, nextDropped: [],
                  expectMaterialChange: false, expectedDue: "2026-12-23T15:00:00Z", expectedRev: "msg-1", expectedSummary: nil),
            .init(name: "Same date-only deadline", initialDue: "2026-12-25", initialRev: "msg-1", initialSummary: "Due Fri",
                  nextDue: "2026-12-25", nextRev: "msg-1", nextTitle: "Pay venue deposit", nextSummary: "New wording", nextDropped: [],
                  expectMaterialChange: false, expectedDue: "2026-12-25", expectedRev: "msg-1", expectedSummary: "New wording"),
            .init(name: "Date-only moving to explicit timestamp", initialDue: "2026-12-23", initialRev: "msg-1", initialSummary: nil,
                  nextDue: "2026-12-23T17:00:00+02:00", nextRev: "msg-1", nextTitle: "Booking", nextSummary: "Due at 17:00", nextDropped: [],
                  expectMaterialChange: true, expectedDue: "2026-12-23T15:00:00Z", expectedRev: "msg-1", expectedSummary: "Due at 17:00"),
            .init(name: "Newly supplied deadline matters", initialDue: nil, initialRev: "msg-1", initialSummary: "No date",
                  nextDue: "2026-12-23", nextRev: "msg-1", nextTitle: "Booking", nextSummary: "Date added", nextDropped: [],
                  expectMaterialChange: true, expectedDue: "2026-12-23", expectedRev: "msg-1", expectedSummary: "Date added"),
            .init(name: "First revision establishes baseline without reopening", initialDue: "2026-12-25", initialRev: nil, initialSummary: "No rev",
                  nextDue: "2026-12-25", nextRev: "msg-baseline", nextTitle: "Booking", nextSummary: "Baseline rev", nextDropped: [],
                  expectMaterialChange: false, expectedDue: "2026-12-25", expectedRev: "msg-baseline", expectedSummary: "Baseline rev"),
            .init(name: "Missing/invalid optional values preserve known data", initialDue: "2026-12-25", initialRev: "msg-1", initialSummary: "Known summary",
                  nextDue: nil, nextRev: nil, nextTitle: "Updated wording", nextSummary: nil, nextDropped: [.dueAt, .revision, .summary, .sourceURL, .action],
                  expectMaterialChange: false, expectedDue: "2026-12-25", expectedRev: "msg-1", expectedSummary: "Known summary"),
            .init(name: "Changed revision alone is material", initialDue: "2026-12-25", initialRev: "msg-1", initialSummary: nil,
                  nextDue: "2026-12-25", nextRev: "msg-2", nextTitle: "Booking", nextSummary: "Details updated", nextDropped: [],
                  expectMaterialChange: true, expectedDue: "2026-12-25", expectedRev: "msg-2", expectedSummary: "Details updated"),
            .init(name: "Changed revision and deadline increment version once", initialDue: "2026-12-25", initialRev: "msg-1", initialSummary: nil,
                  nextDue: "2026-12-23", nextRev: "msg-2", nextTitle: "Booking", nextSummary: "Moved up", nextDropped: [],
                  expectMaterialChange: true, expectedDue: "2026-12-23", expectedRev: "msg-2", expectedSummary: "Moved up")
        ]

        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let url = try XCTUnwrap(RoutineTaskExtractor.validatedSourceURL("https://mail.google.com/mail/u/0/#inbox/11111111111111d1"))
        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        for tc in cases {
            var state = RoutineTaskReducerState(scope: scope)
            let f1 = makeFinding(key: key, title: "Booking", summary: tc.initialSummary,
                                 dueAt: tc.initialDue.flatMap(RoutineTaskDueDate.parse), revision: tc.initialRev,
                                 sourceURL: url, action: .draftReply)
            RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r1", ordinal: 1, promptPosition: 1, tasks: [f1]), observedAt: baseDate), to: &state)
            RoutineTaskReducer.apply(.settle(identity: identity, displayedVersion: 1, at: baseDate.addingTimeInterval(30)), to: &state)

            let f2 = makeFinding(key: key, title: tc.nextTitle, summary: tc.nextSummary,
                                 dueAt: tc.nextDue.flatMap(RoutineTaskDueDate.parse), revision: tc.nextRev,
                                 sourceURL: nil, action: .review, droppedFields: tc.nextDropped)
            let t2 = baseDate.addingTimeInterval(600)
            RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r2", ordinal: 2, promptPosition: 3, tasks: [f2]), observedAt: t2), to: &state)

            let task = try XCTUnwrap(state.task(for: identity), tc.name)
            XCTAssertEqual(task.version, tc.expectMaterialChange ? 2 : 1, tc.name)
            XCTAssertEqual(task.triageState, tc.expectMaterialChange ? .open : .settled, tc.name)
            XCTAssertEqual(task.isUpdated, tc.expectMaterialChange, tc.name)
            XCTAssertEqual(task.dueAt, tc.expectedDue.flatMap(RoutineTaskDueDate.parse), tc.name)
            XCTAssertEqual(task.sourceRevision, tc.expectedRev, tc.name)
            XCTAssertEqual(task.title, tc.nextTitle, tc.name)
            XCTAssertEqual(task.summary, tc.expectedSummary, tc.name)
            XCTAssertEqual(task.sourceURL, url, tc.name)
            XCTAssertEqual(task.lastSeenAt, t2, tc.name)
            if tc.nextDropped.contains(.action) { XCTAssertEqual(task.action, .draftReply, tc.name) }
        }
    }

    func testMissingActionRetainsKnownActionUntilExplicitReview() throws {
        var state = RoutineTaskReducerState(scope: scope)
        for (index, action) in ["draft_reply", nil, "invalid", "review"].enumerated() {
            let item = #"{"source":"gmail","threadId":"11111111111111d1","key":"11111111111111d2:confirm_booking","title":"Booking""#
            let extra = action.map { ",\"action\":\"\($0)\"" } ?? ""
            let raw = "```vela-tasks\n{\"version\":1,\"coverage\":\"complete\",\"issues\":[],\"tasks\":[\(item)\(extra)}]}\n```"
            let report = try XCTUnwrap(RoutineTaskExtractor.extract(from: raw).envelope)
            let run = makeObservation(routineId: "mail", runId: "run-\(index)", promptPosition: index * 2,
                                      outcome: .extracted(report))
            RoutineTaskReducer.apply(.observeRun(run, observedAt: baseDate), to: &state)
            XCTAssertEqual(state.tasksByID.values.first?.action, index == 3 ? .review : .draftReply)
        }
    }

    func testDateOnlyOverdueRespectsLocalCalendarEndOfDay() throws {
        let dec23 = try XCTUnwrap(RoutineTaskDueDate.parse("2026-12-23"))
        var tallinn = Calendar(identifier: .gregorian)
        tallinn.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 2 * 3600))
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -5 * 3600))

        XCTAssertFalse(dec23.isOverdue(at: parseInstant("2026-12-23T21:59:59Z"), calendar: tallinn))
        let tallinnMidnight = parseInstant("2026-12-23T22:00:00Z")
        XCTAssertTrue(dec23.isOverdue(at: tallinnMidnight, calendar: tallinn))
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = tallinn.timeZone
        XCTAssertFalse(dec23.isOverdue(at: tallinnMidnight.addingTimeInterval(-1), calendar: buddhist))
        XCTAssertFalse(dec23.isOverdue(at: tallinnMidnight, calendar: newYork))
    }

    // MARK: - 3. Omission, Degraded Routines & Unchanged Reappearance

    func testOmissionDegradedStatesAndUnchangedReappearanceTable() throws {
        enum InterveningEvent: String, CaseIterable {
            case completeEmptyCheck, partialOmission, unavailableAccess, failedRun, malformedReport
            case proseOnlyRun, schedulePaused, scheduleDeleted, accessLost, routineRebound
        }

        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let finding = makeFinding(key: key, title: "Confirm booking", summary: "Reply by Friday.", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1", action: .draftReply)
        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        for startSettled in [false, true] {
            for event in InterveningEvent.allCases {
                let label = "\(startSettled ? "settled" : "open")/\(event.rawValue)"
                var state = RoutineTaskReducerState(scope: scope)

                RoutineTaskReducer.apply(
                    .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "thread-a", runId: "r1", ordinal: 1, promptPosition: 1,
                                                startedAt: "2026-12-21T08:00:00Z", completedAt: "2026-12-21T08:01:00Z", tasks: [finding]),
                                observedAt: baseDate),
                    to: &state
                )
                if startSettled {
                    RoutineTaskReducer.apply(.settle(identity: identity, displayedVersion: 1, at: baseDate.addingTimeInterval(30)), to: &state)
                }

                let t2 = baseDate.addingTimeInterval(600)
                var activeThread = "thread-a"
                switch event {
                case .completeEmptyCheck:
                    RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "r2", ordinal: 2, promptPosition: 3, tasks: []), observedAt: t2), to: &state)
                case .partialOmission:
                    RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "r2", ordinal: 2, promptPosition: 3, coverage: .partial, issues: ["Timed out"], tasks: []), observedAt: t2), to: &state)
                case .unavailableAccess:
                    // Even if raw envelope mistakenly carried tasks/suggestions, unavailable ignores all items.
                    let unavail = RoutineTaskEnvelope(version: 1, coverage: .unavailable, issues: ["OAuth expired"], tasks: [finding], suggestions: [.init(itemIndex: 1, title: "Ignored", reasons: [.missingOrInvalidKey])], ignoredTaskCount: 1)
                    RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "r2", ordinal: 2, promptPosition: 3, outcome: .extracted(unavail)), observedAt: t2), to: &state)
                case .failedRun:
                    RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "r2", ordinal: 2, promptPosition: 3, status: "failed", outcome: .failed(status: "failed")), observedAt: t2), to: &state)
                case .malformedReport:
                    RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "r2", ordinal: 2, promptPosition: 3, outcome: .malformedEnvelope(.malformedJSON)), observedAt: t2), to: &state)
                case .proseOnlyRun:
                    RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "r2", ordinal: 2, promptPosition: 3, outcome: .proseOnly), observedAt: t2), to: &state)
                case .schedulePaused:
                    RoutineTaskReducer.apply(.updateRoutineStatus(routineId: "routine-1", status: .paused, at: t2), to: &state)
                case .scheduleDeleted:
                    RoutineTaskReducer.apply(.updateRoutineStatus(routineId: "routine-1", status: .deleted, at: t2), to: &state)
                case .accessLost:
                    RoutineTaskReducer.apply(.updateRoutineStatus(routineId: "routine-1", status: .accessLost, detail: "Disconnected", at: t2), to: &state)
                case .routineRebound:
                    activeThread = "thread-b"
                    RoutineTaskReducer.apply(.rebindRoutine(routineId: "routine-1", newBoundThreadId: activeThread, at: t2), to: &state)
                }

                if [.failedRun, .malformedReport, .routineRebound].contains(event) {
                    XCTAssertNil(state.routineStates["routine-1"]?.latestCoverage, label)
                }
                let preserved = try XCTUnwrap(state.task(for: identity), label)
                XCTAssertEqual(preserved.triageState, startSettled ? .settled : .open, label)
                XCTAssertEqual(preserved.version, 1, label)
                XCTAssertFalse(preserved.isUpdated, label)
                XCTAssertEqual(preserved.lastSeenAt, baseDate, label)
                XCTAssertEqual(state.openBadgeCount, startSettled ? 0 : 1, label)
                XCTAssertTrue(state.suggestionsByID.isEmpty, label)

                let expectStale = ![.completeEmptyCheck, .partialOmission, .proseOnlyRun].contains(event)
                XCTAssertEqual(state.hasStaleOrUnavailableProvenance(for: identity), expectStale, label)

                if event == .routineRebound {
                    let empty = makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "empty",
                                                ordinal: 0, promptPosition: 0, tasks: [])
                    RoutineTaskReducer.apply(.observeRun(empty, observedAt: t2), to: &state)
                    XCTAssertTrue(state.hasStaleOrUnavailableProvenance(for: identity))
                }

                // Unchanged reappearance keeps state & version and refreshes lastSeenAt.
                let t3 = baseDate.addingTimeInterval(1200)
                RoutineTaskReducer.apply(
                    .observeRun(makeObservation(routineId: "routine-1", boundThreadId: activeThread, runId: "r3",
                                                ordinal: activeThread == "thread-b" ? 1 : 3, promptPosition: activeThread == "thread-b" ? 1 : 5,
                                                startedAt: "2026-12-21T08:20:00Z", completedAt: "2026-12-21T08:21:00Z", tasks: [finding]),
                                observedAt: t3),
                    to: &state
                )
                let reappeared = try XCTUnwrap(state.task(for: identity), label)
                XCTAssertEqual(reappeared.triageState, startSettled ? .settled : .open, label)
                XCTAssertEqual(reappeared.version, 1, label)
                XCTAssertFalse(reappeared.isUpdated, label)
                XCTAssertEqual(reappeared.lastSeenAt, t3, label)
                XCTAssertFalse(state.hasStaleOrUnavailableProvenance(for: identity), label)
            }
        }
    }

    // MARK: - 4. Identity, Mailbox Rules, Suggestions & Two Obligations in One Email

    func testTwoObligationsInOneEmailAreTrackedIndependently() throws {
        var state = RoutineTaskReducerState(scope: scope)
        let keyBooking = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let keyDeposit = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:pay_deposit"))

        // Same Gmail threadId and identical title on purpose: must track by obligation key, never title.
        let run1 = makeObservation(routineId: "routine-1", runId: "r1", ordinal: 1, promptPosition: 1, tasks: [
            makeFinding(itemIndex: 0, key: keyBooking, title: "Confirm the booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1"),
            makeFinding(itemIndex: 1, key: keyDeposit, title: "Confirm the booking", dueAt: RoutineTaskDueDate.parse("2026-12-28"), revision: "msg-1")
        ])
        RoutineTaskReducer.apply(.observeRun(run1, observedAt: baseDate), to: &state)
        XCTAssertEqual(state.tasksByID.count, 2)
        XCTAssertEqual(state.openBadgeCount, 2)

        let bookingID = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: keyBooking)
        let depositID = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: keyDeposit)

        RoutineTaskReducer.apply(.settle(identity: bookingID, displayedVersion: 1, at: baseDate.addingTimeInterval(30)), to: &state)
        XCTAssertEqual(state.task(for: bookingID)?.section, .settled)
        XCTAssertEqual(state.task(for: depositID)?.section, .open)
        XCTAssertEqual(state.openBadgeCount, 1)

        // Updating deposit leaves booking settled at v1.
        let run2 = makeObservation(routineId: "routine-1", runId: "r2", ordinal: 2, promptPosition: 3, tasks: [
            makeFinding(itemIndex: 0, key: keyBooking, title: "Confirm the booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1"),
            makeFinding(itemIndex: 1, key: keyDeposit, title: "Pay venue deposit", dueAt: RoutineTaskDueDate.parse("2026-12-24"), revision: "msg-2")
        ])
        RoutineTaskReducer.apply(.observeRun(run2, observedAt: baseDate.addingTimeInterval(120)), to: &state)
        XCTAssertEqual(state.task(for: bookingID)?.section, .settled)
        XCTAssertEqual(state.task(for: bookingID)?.version, 1)
        XCTAssertEqual(state.task(for: depositID)?.section, .open)
        XCTAssertEqual(state.task(for: depositID)?.version, 2)
        XCTAssertEqual(state.task(for: depositID)?.isUpdated, true)
    }

    func testMailboxScopingNeverTrustsRawClaimsAndMergesOnlyWhenVerified() throws {
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let t1 = baseDate
        let t2 = baseDate.addingTimeInterval(600)

        // 1. Single-mailbox routines ignore any raw finding.mailbox claim and stay routine-scoped.
        var unverifiedState = RoutineTaskReducerState(scope: scope)
        let spoofedClaim = RoutineTaskFinding(
            itemIndex: 0, mailbox: "claimed@example.com", threadId: "11111111111111d1",
            key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1"
        )
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-a", boundThreadId: "bt-a", runId: "ra-1", ordinal: 1, promptPosition: 1, tasks: [spoofedClaim]), mailboxContext: .singleMailboxRoutine, observedAt: t1), to: &unverifiedState)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-b", boundThreadId: "bt-b", runId: "rb-1", ordinal: 1, promptPosition: 1, tasks: [spoofedClaim]), mailboxContext: .singleMailboxRoutine, observedAt: t2), to: &unverifiedState)
        XCTAssertEqual(unverifiedState.tasksByID.count, 2)
        XCTAssertEqual(Set(unverifiedState.tasksByID.keys.map(\.mailboxScope)), [.routine("routine-a"), .routine("routine-b")])

        // 2. Raw report JSON asserting "mailbox" becomes an ambiguousMailbox suggestion, never a task.
        let rawReport = """
        Check booking.

        ```vela-tasks
        {"version":1,"coverage":"complete","issues":[],"tasks":[{"source":"gmail","mailbox":"spoof@example.com","threadId":"11111111111111d1","key":"11111111111111d2:confirm_booking","title":"Confirm booking"}]}
        ```
        """
        let extracted = try XCTUnwrap(RoutineTaskExtractor.extract(from: rawReport).envelope)
        var rawClaimState = RoutineTaskReducerState(scope: scope)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-a", boundThreadId: "bt-a", runId: "ra-1", ordinal: 1, promptPosition: 1, outcome: .extracted(extracted)), mailboxContext: .verified("real@example.com"), observedAt: t1), to: &rawClaimState)
        XCTAssertTrue(rawClaimState.tasksByID.isEmpty)
        XCTAssertEqual(rawClaimState.openBadgeCount, 0)
        XCTAssertEqual(rawClaimState.suggestionsByID.values.first?.suggestion.reasons, [.ambiguousMailbox])

        // 3. Verified connector mailbox merges across routines and tracks per-routine provenance.
        var verifiedState = RoutineTaskReducerState(scope: scope)
        let finding = makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1")
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-a", boundThreadId: "bt-a", runId: "ra-1", ordinal: 1, promptPosition: 1, startedAt: "2026-12-21T08:00:00Z", completedAt: "2026-12-21T08:01:00Z", tasks: [finding]), mailboxContext: .verified("me@example.com"), observedAt: t1), to: &verifiedState)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-b", boundThreadId: "bt-b", runId: "rb-1", ordinal: 1, promptPosition: 1, startedAt: "2026-12-21T08:10:00Z", completedAt: "2026-12-21T08:11:00Z", tasks: [finding]), mailboxContext: .verified("me@example.com"), observedAt: t2), to: &verifiedState)
        XCTAssertEqual(verifiedState.tasksByID.count, 1)
        let mergedID = RoutineTaskIdentity(scope: scope, mailboxScope: .mailbox("me@example.com"), threadId: "11111111111111d1", obligationKey: key)
        let merged = try XCTUnwrap(verifiedState.task(for: mergedID))
        XCTAssertEqual(merged.routineProvenance["routine-a"]?.latestRunId, "ra-1")
        XCTAssertEqual(merged.routineProvenance["routine-a"]?.lastSeenAt, t1)
        XCTAssertEqual(merged.routineProvenance["routine-b"]?.latestRunId, "rb-1")
        XCTAssertEqual(merged.routineProvenance["routine-b"]?.lastSeenAt, t2)

        // 4. Ambiguous or invalid connector mailbox demotes findings to run-local suggestions.
        for badContext in [RoutineTaskMailboxContext.ambiguous, .verified("a@example.org, c@example.net"), .verified("   ")] {
            var ambiguousState = RoutineTaskReducerState(scope: scope)
            RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-a", boundThreadId: "bt-a", runId: "ra-1", ordinal: 1, promptPosition: 1, tasks: [finding]), mailboxContext: badContext, observedAt: t1), to: &ambiguousState)
            XCTAssertTrue(ambiguousState.tasksByID.isEmpty)
            XCTAssertEqual(ambiguousState.openBadgeCount, 0)
            let suggestionID = RoutineTaskSuggestionID(scope: scope, routineId: "routine-a", boundThreadId: "bt-a", runId: "ra-1", itemIndex: 0)
            XCTAssertEqual(ambiguousState.suggestion(for: suggestionID)?.suggestion.reasons, [.ambiguousMailbox])
        }
    }

    func testRunLocalSuggestionsNeverMergeReopenOrCountInBadge() throws {
        var state = RoutineTaskReducerState(scope: scope)
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let stableID = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r1", ordinal: 1, promptPosition: 1, tasks: [makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1")]), observedAt: baseDate), to: &state)
        RoutineTaskReducer.apply(.settle(identity: stableID, displayedVersion: 1, at: baseDate.addingTimeInterval(30)), to: &state)

        let weak = RoutineTaskSuggestion(itemIndex: 0, threadId: "11111111111111d1", key: nil, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-23"), reasons: [.missingOrInvalidKey])
        let run2 = makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r2", ordinal: 2, promptPosition: 3, tasks: [], suggestions: [weak])
        RoutineTaskReducer.apply(.observeRun(run2, observedAt: baseDate.addingTimeInterval(120)), to: &state)
        XCTAssertEqual(RoutineTaskReducer.apply(.observeRun(run2, observedAt: baseDate.addingTimeInterval(130)), to: &state), .ignored(.duplicateRun))

        let run3 = makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r3", ordinal: 3, promptPosition: 5, tasks: [], suggestions: [weak])
        RoutineTaskReducer.apply(.observeRun(run3, observedAt: baseDate.addingTimeInterval(240)), to: &state)

        XCTAssertEqual(state.task(for: stableID)?.section, .settled)
        XCTAssertEqual(state.task(for: stableID)?.version, 1)
        XCTAssertEqual(state.openBadgeCount, 0)
        XCTAssertEqual(state.suggestionsByID.count, 2)
        XCTAssertEqual(state.suggestions(forRoutineId: "routine-1", runId: "r2").count, 1)
        XCTAssertEqual(state.suggestions(forRoutineId: "routine-1", runId: "r3").count, 1)
    }

    // MARK: - 5. Source Conflicts & Ordering

    func testCrossRoutineSourceConflictsTable() throws {
        struct Case {
            let name: String
            let runAStart: String?; let runAEnd: String?; let runARev: String; let runADue: String
            let runBStart: String?; let runBEnd: String?; let runBRev: String; let runBDue: String
            let expectedVersion: Int; let expectedRev: String; let expectedDue: String; let expectedTitle: String
            let expectConflict: Bool; let expectReopened: Bool; let expectLastSeenAdvanced: Bool
        }

        let cases: [Case] = [
            .init(name: "Missing timestamps retain prior value and surface Check source",
                  runAStart: nil, runAEnd: nil, runARev: "aaaa", runADue: "2026-12-25",
                  runBStart: nil, runBEnd: nil, runBRev: "zzzz", runBDue: "2026-12-23",
                  expectedVersion: 1, expectedRev: "aaaa", expectedDue: "2026-12-25", expectedTitle: "Title A",
                  expectConflict: true, expectReopened: false, expectLastSeenAdvanced: true),
            .init(name: "Opaque message IDs are never ordered lexicographically (zzzz vs aaaa)",
                  runAStart: nil, runAEnd: nil, runARev: "zzzz", runADue: "2026-12-25",
                  runBStart: nil, runBEnd: nil, runBRev: "aaaa", runBDue: "2026-12-23",
                  expectedVersion: 1, expectedRev: "zzzz", expectedDue: "2026-12-25", expectedTitle: "Title A",
                  expectConflict: true, expectReopened: false, expectLastSeenAdvanced: true),
            .init(name: "Overlapping run windows retain prior value and surface Check source",
                  runAStart: "2026-12-21T08:00:00Z", runAEnd: "2026-12-21T08:05:00Z", runARev: "rev-a", runADue: "2026-12-25",
                  runBStart: "2026-12-21T08:02:00Z", runBEnd: "2026-12-21T08:06:00Z", runBRev: "rev-b", runBDue: "2026-12-23",
                  expectedVersion: 1, expectedRev: "rev-a", expectedDue: "2026-12-25", expectedTitle: "Title A",
                  expectConflict: true, expectReopened: false, expectLastSeenAdvanced: true),
            .init(name: "Strictly newer cross-routine run updates cleanly",
                  runAStart: "2026-12-21T08:00:00Z", runAEnd: "2026-12-21T08:01:00Z", runARev: "rev-a", runADue: "2026-12-25",
                  runBStart: "2026-12-21T09:00:00Z", runBEnd: "2026-12-21T09:01:00Z", runBRev: "rev-b", runBDue: "2026-12-23",
                  expectedVersion: 2, expectedRev: "rev-b", expectedDue: "2026-12-23", expectedTitle: "Title B",
                  expectConflict: false, expectReopened: true, expectLastSeenAdvanced: true),
            .init(name: "Strictly older cross-routine run is ignored as stale without advancing lastSeenAt",
                  runAStart: "2026-12-21T09:00:00Z", runAEnd: "2026-12-21T09:01:00Z", runARev: "rev-new", runADue: "2026-12-23",
                  runBStart: "2026-12-21T08:00:00Z", runBEnd: "2026-12-21T08:01:00Z", runBRev: "rev-old", runBDue: "2026-12-25",
                  expectedVersion: 1, expectedRev: "rev-new", expectedDue: "2026-12-23", expectedTitle: "Title A",
                  expectConflict: false, expectReopened: false, expectLastSeenAdvanced: false)
        ]

        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .mailbox("me@example.com"), threadId: "11111111111111d1", obligationKey: key)

        for tc in cases {
            var state = RoutineTaskReducerState(scope: scope)
            let fA = makeFinding(key: key, title: "Title A", summary: "Summary A", dueAt: RoutineTaskDueDate.parse(tc.runADue), revision: tc.runARev)
            let fB = makeFinding(key: key, title: "Title B", summary: "Summary B", dueAt: RoutineTaskDueDate.parse(tc.runBDue), revision: tc.runBRev)

            RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-a", boundThreadId: "bt-a", runId: "ra-1", ordinal: 1, promptPosition: 1, startedAt: tc.runAStart, completedAt: tc.runAEnd, tasks: [fA]), mailboxContext: .verified("me@example.com"), observedAt: baseDate), to: &state)
            RoutineTaskReducer.apply(.settle(identity: identity, displayedVersion: 1, at: baseDate.addingTimeInterval(30)), to: &state)

            let t2 = baseDate.addingTimeInterval(300)
            RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-b", boundThreadId: "bt-b", runId: "rb-1", ordinal: 1, promptPosition: 1, startedAt: tc.runBStart, completedAt: tc.runBEnd, tasks: [fB]), mailboxContext: .verified("me@example.com"), observedAt: t2), to: &state)

            let task = try XCTUnwrap(state.task(for: identity), tc.name)
            XCTAssertEqual(task.version, tc.expectedVersion, tc.name)
            XCTAssertEqual(task.sourceRevision, tc.expectedRev, tc.name)
            XCTAssertEqual(task.dueAt, RoutineTaskDueDate.parse(tc.expectedDue), tc.name)
            XCTAssertEqual(task.title, tc.expectedTitle, tc.name)
            XCTAssertEqual(task.needsSourceCheck, tc.expectConflict, tc.name)
            XCTAssertEqual(task.triageState, tc.expectReopened ? .open : .settled, tc.name)
            XCTAssertEqual(task.lastSeenAt, tc.expectLastSeenAdvanced ? t2 : baseDate, tc.name)
            XCTAssertEqual(Set(task.routineProvenance.keys), ["routine-a", "routine-b"], tc.name)
        }
    }

    func testInRunConflictingDuplicateAndConflictResolution() throws {
        var state = RoutineTaskReducerState(scope: scope)
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        let other = RoutineTaskFinding(
            itemIndex: 1, source: try XCTUnwrap(RoutineTaskSource(rawValue: "other")),
            threadId: identity.threadId, key: key, title: "Independent task"
        )
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r1", ordinal: 1, promptPosition: 1, tasks: [makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1"), other]), observedAt: baseDate), to: &state)

        let ambiguousReport = """
        Conflicting dates.

        ```vela-tasks
        {"version":1,"coverage":"complete","issues":[],"tasks":[
          {"source":"routine","threadId":"11111111111111d1","key":"11111111111111d2:confirm_booking","title":"Confirm booking","dueAt":"2026-12-23","revision":"msg-2"},
          {"source":"routine","threadId":"11111111111111d1","key":"11111111111111d2:confirm_booking","title":"Confirm booking","dueAt":"2026-12-24","revision":"msg-3"}
        ]}
        ```
        """
        let envelope = try XCTUnwrap(RoutineTaskExtractor.extract(from: ambiguousReport).envelope)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r2", ordinal: 2, promptPosition: 3, outcome: .extracted(envelope)), observedAt: baseDate.addingTimeInterval(300)), to: &state)

        let conflicted = try XCTUnwrap(state.task(for: identity))
        XCTAssertEqual(conflicted.dueAt, RoutineTaskDueDate.parse("2026-12-25"))
        XCTAssertEqual(conflicted.sourceRevision, "msg-1")
        XCTAssertEqual(conflicted.version, 1)
        XCTAssertTrue(conflicted.needsSourceCheck)
        XCTAssertEqual(conflicted.sourceConflict?.reason, .ambiguousDuplicateInRun)
        XCTAssertEqual(state.suggestions(forRoutineId: "routine-1", runId: "r2").count, 2)
        let independent = try XCTUnwrap(state.task(for: other.identity(in: scope, routineId: "routine-1")))
        XCTAssertFalse(independent.needsSourceCheck)
        XCTAssertEqual(state.openBadgeCount, 2)

        // Subsequent clean run resolves the conflict and updates to Wednesday.
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r3", ordinal: 3, promptPosition: 5, tasks: [makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-23"), revision: "msg-2")]), observedAt: baseDate.addingTimeInterval(600)), to: &state)
        let resolved = try XCTUnwrap(state.task(for: identity))
        XCTAssertFalse(resolved.needsSourceCheck)
        XCTAssertEqual(resolved.version, 2)
        XCTAssertEqual(resolved.dueAt, RoutineTaskDueDate.parse("2026-12-23"))
        XCTAssertTrue(resolved.isUpdated)
    }

    func testCrossRoutineConflictResolutionPaths() throws {
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .mailbox("me@example.com"), threadId: "11111111111111d1", obligationKey: key)
        let friday = makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1")
        let wednesday = makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-23"), revision: "msg-2")

        // Path A: Conflicting routine later agrees on Friday -> clears conflict at v1.
        var stateA = RoutineTaskReducerState(scope: scope)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "ra", boundThreadId: "bta", runId: "ra1", ordinal: 1, promptPosition: 1, tasks: [friday]), mailboxContext: .verified("me@example.com"), observedAt: baseDate), to: &stateA)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "rb", boundThreadId: "btb", runId: "rb1", ordinal: 1, promptPosition: 1, tasks: [wednesday]), mailboxContext: .verified("me@example.com"), observedAt: baseDate.addingTimeInterval(60)), to: &stateA)
        XCTAssertTrue(try XCTUnwrap(stateA.task(for: identity)).needsSourceCheck)

        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "rb", boundThreadId: "btb", runId: "rb2", ordinal: 2, promptPosition: 3, tasks: [friday]), mailboxContext: .verified("me@example.com"), observedAt: baseDate.addingTimeInterval(120)), to: &stateA)
        let taskA = try XCTUnwrap(stateA.task(for: identity))
        XCTAssertFalse(taskA.needsSourceCheck)
        XCTAssertEqual(taskA.version, 1)

        // A report without the disputed fields cannot resolve the conflict.
        var missing = RoutineTaskReducerState(scope: scope)
        let reports = [("a", friday), ("b", wednesday), ("b", makeFinding(key: key, title: "Booking"))]
        for (offset, (routine, item)) in reports.enumerated() {
            let run = makeObservation(routineId: routine, runId: "r\(offset)", promptPosition: offset * 2, tasks: [item])
            RoutineTaskReducer.apply(.observeRun(run, mailboxContext: .verified("me@example.com"), observedAt: baseDate), to: &missing)
        }
        XCTAssertTrue(try XCTUnwrap(missing.task(for: identity)).needsSourceCheck)

        // Path B: Original routine catches up to Wednesday -> both agree, clears conflict & bumps v2.
        var stateB = RoutineTaskReducerState(scope: scope)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "ra", boundThreadId: "bta", runId: "ra1", ordinal: 1, promptPosition: 1, tasks: [friday]), mailboxContext: .verified("me@example.com"), observedAt: baseDate), to: &stateB)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "rb", boundThreadId: "btb", runId: "rb1", ordinal: 1, promptPosition: 1, tasks: [wednesday]), mailboxContext: .verified("me@example.com"), observedAt: baseDate.addingTimeInterval(60)), to: &stateB)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "ra", boundThreadId: "bta", runId: "ra2", ordinal: 2, promptPosition: 3, tasks: [wednesday]), mailboxContext: .verified("me@example.com"), observedAt: baseDate.addingTimeInterval(120)), to: &stateB)
        let taskB = try XCTUnwrap(stateB.task(for: identity))
        XCTAssertFalse(taskB.needsSourceCheck)
        XCTAssertEqual(taskB.version, 2)
        XCTAssertEqual(taskB.dueAt, RoutineTaskDueDate.parse("2026-12-23"))
        XCTAssertTrue(taskB.isUpdated)
    }

    // MARK: - 6. Stale, Duplicate & Out-of-Order Observations

    func testRejectsStaleDuplicateAndOutOfOrderObservationsTable() throws {
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let friday = makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "msg-1")
        let wednesday = makeFinding(key: key, title: "Confirm booking", dueAt: RoutineTaskDueDate.parse("2026-12-23"), revision: "msg-2")
        let otherScope = RoutineTaskScope(serverId: serverID, accountId: "acct-local-2", projectId: scope.projectId)
        let otherIdentity = RoutineTaskIdentity(scope: otherScope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        struct Case {
            let name: String
            let setup: (inout RoutineTaskReducerState) -> Void
            let action: RoutineTaskReducerAction
            let expected: RoutineTaskRejectionReason
        }

        let tLater = baseDate.addingTimeInterval(300)
        let cases: [Case] = [
            .init(name: "Duplicate run ID", setup: { _ in },
                  action: .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r2", ordinal: 5, promptPosition: 10, tasks: [wednesday]), observedAt: tLater),
                  expected: .duplicateRun),
            .init(name: "Older ordinal", setup: { _ in },
                  action: .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r-old-ord", ordinal: 4, promptPosition: 12, tasks: [wednesday]), observedAt: tLater),
                  expected: .staleOrOutOfOrderRun),
            .init(name: "Equal ordinal", setup: { _ in },
                  action: .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r-eq-ord", ordinal: 5, promptPosition: 12, tasks: [wednesday]), observedAt: tLater),
                  expected: .staleOrOutOfOrderRun),
            .init(name: "Older promptPosition", setup: { _ in },
                  action: .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r-old-pos", ordinal: 6, promptPosition: 9, tasks: [wednesday]), observedAt: tLater),
                  expected: .staleOrOutOfOrderRun),
            .init(name: "Mismatched projectId", setup: { _ in },
                  action: .observeRun(makeObservation(routineId: "routine-1", projectId: "proj-other", boundThreadId: "bt-1", runId: "r3", ordinal: 6, promptPosition: 12, tasks: [wednesday]), observedAt: tLater),
                  expected: .scopeMismatch),
            .init(name: "Mismatched expectedScope", setup: { _ in },
                  action: .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r3", ordinal: 6, promptPosition: 12, tasks: [wednesday]), observedAt: tLater, expectedScope: otherScope),
                  expected: .scopeMismatch),
            .init(name: "Stale epoch after advanceEpoch", setup: { RoutineTaskReducer.apply(.advanceEpoch, to: &$0) },
                  action: .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r3", ordinal: 6, promptPosition: 12, tasks: [wednesday]), observedAt: tLater, expectedEpoch: 0),
                  expected: .epochMismatch),
            .init(name: "Retired boundThreadId after rebindRoutine", setup: { [baseDate] in RoutineTaskReducer.apply(.rebindRoutine(routineId: "routine-1", newBoundThreadId: "bt-2", at: baseDate.addingTimeInterval(200)), to: &$0) },
                  action: .observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r3", ordinal: 6, promptPosition: 12, tasks: [wednesday]), observedAt: tLater),
                  expected: .staleBinding),
            .init(name: "Foreign scope on local settle", setup: { _ in },
                  action: .settle(identity: otherIdentity, displayedVersion: 1, at: tLater),
                  expected: .scopeMismatch)
        ]

        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        for tc in cases {
            var state = RoutineTaskReducerState(scope: scope)
            RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", boundThreadId: "bt-1", runId: "r2", ordinal: 5, promptPosition: 10, tasks: [friday]), observedAt: baseDate), to: &state)
            tc.setup(&state)
            let before = state

            let outcome = RoutineTaskReducer.apply(tc.action, to: &state)
            XCTAssertEqual(outcome, .ignored(tc.expected), tc.name)
            XCTAssertEqual(state, before, tc.name)
            XCTAssertEqual(state.task(for: identity)?.version, 1, tc.name)
        }
    }

    // MARK: - 7. Local Decisions, Linked Thread Rules, Archived Muting & Section Sorting

    func testLocalSettleReopenAndArchiveMutesFutureRevisions() throws {
        var state = RoutineTaskReducerState(scope: scope)
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r1", ordinal: 1, promptPosition: 1, tasks: [makeFinding(key: key, title: "Booking", dueAt: RoutineTaskDueDate.parse("2026-12-25"), revision: "m1")]), observedAt: baseDate), to: &state)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r2", ordinal: 2, promptPosition: 3, tasks: [makeFinding(key: key, title: "Booking", dueAt: RoutineTaskDueDate.parse("2026-12-23"), revision: "m2")]), observedAt: baseDate.addingTimeInterval(60)), to: &state)

        // Calling reopen on an already-open updated task is a no-op that preserves Updated.
        XCTAssertEqual(RoutineTaskReducer.apply(.reopen(identity: identity, at: baseDate.addingTimeInterval(70)), to: &state), .ignored(.noChange))
        XCTAssertEqual(state.task(for: identity)?.isUpdated, true)

        // Settling stale displayedVersion 1 acknowledges v1 only and keeps v2 open with Updated.
        XCTAssertEqual(RoutineTaskReducer.apply(.settle(identity: identity, displayedVersion: 1, at: baseDate.addingTimeInterval(90)), to: &state), .ignored(.staleVersion))
        let afterStale = try XCTUnwrap(state.task(for: identity))
        XCTAssertEqual(afterStale.triageState, .open)
        XCTAssertEqual(afterStale.acknowledgedVersion, 1)
        XCTAssertTrue(afterStale.isUpdated)

        // Launch thread for v2 -> In Thread; settle v2 locally -> Settled, clears active handling & Updated, preserves link.
        RoutineTaskReducer.apply(.confirmThreadLaunch(identity: identity, threadId: "chat-1", submittedVersion: 2, at: baseDate.addingTimeInterval(100)), to: &state)
        XCTAssertEqual(state.task(for: identity)?.section, .inThread)

        RoutineTaskReducer.apply(.settle(identity: identity, displayedVersion: 2, at: baseDate.addingTimeInterval(120)), to: &state)
        let settled = try XCTUnwrap(state.task(for: identity))
        XCTAssertEqual(settled.section, .settled)
        XCTAssertEqual(settled.acknowledgedVersion, 2)
        XCTAssertNil(settled.handledVersion)
        XCTAssertEqual(settled.linkedThreadId, "chat-1")
        XCTAssertFalse(settled.isUpdated)

        // Reopen returns to Open, clears active handling, retains link.
        RoutineTaskReducer.apply(.reopen(identity: identity, at: baseDate.addingTimeInterval(150)), to: &state)
        let reopened = try XCTUnwrap(state.task(for: identity))
        XCTAssertEqual(reopened.section, .open)
        XCTAssertNil(reopened.handledVersion)
        XCTAssertEqual(reopened.linkedThreadId, "chat-1")

        // Archive mutes future revisions while retaining linkedThreadId independently of triage state.
        RoutineTaskReducer.apply(.archive(identity: identity, at: baseDate.addingTimeInterval(180)), to: &state)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r3", ordinal: 3, promptPosition: 5, tasks: [makeFinding(key: key, title: "Urgent change", dueAt: RoutineTaskDueDate.parse("2026-12-22"), revision: "m3")]), observedAt: baseDate.addingTimeInterval(300)), to: &state)

        let archived = try XCTUnwrap(state.task(for: identity))
        XCTAssertEqual(archived.triageState, .archived)
        XCTAssertEqual(archived.section, .archived)
        XCTAssertFalse(archived.isUpdated)
        XCTAssertNil(archived.handledVersion)
        XCTAssertEqual(archived.linkedThreadId, "chat-1")
        XCTAssertEqual(state.openBadgeCount, 0)
        XCTAssertTrue(state.tasks(in: .open, now: baseDate).isEmpty)
        XCTAssertTrue(state.tasks(in: .inThread, now: baseDate).isEmpty)
        XCTAssertTrue(state.tasks(in: .settled, now: baseDate).isEmpty)
        XCTAssertEqual(state.tasks(in: .archived, now: baseDate).map(\.identity), [identity])

        // Late launch confirmation on an archived task must not reopen or enter In Thread.
        RoutineTaskReducer.apply(.confirmThreadLaunch(identity: identity, threadId: "chat-2", submittedVersion: 3, at: baseDate.addingTimeInterval(330)), to: &state)
        XCTAssertEqual(state.task(for: identity)?.section, .archived)
        XCTAssertNil(state.task(for: identity)?.handledVersion)
    }

    func testLinkedThreadStatusEdgeCasesUnavailableArchiveAmbiguousFirstAndStaleLaunch() throws {
        var state = RoutineTaskReducerState(scope: scope)
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let identity = RoutineTaskIdentity(scope: scope, mailboxScope: .routine("routine-1"), threadId: "11111111111111d1", obligationKey: key)

        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r1", ordinal: 1, promptPosition: 1, tasks: [makeFinding(key: key, title: "Booking", revision: "m1")]), observedAt: baseDate), to: &state)
        RoutineTaskReducer.apply(.confirmThreadLaunch(identity: identity, threadId: "chat-1", submittedVersion: 1, assumedInitiallyUnsettled: false, at: baseDate.addingTimeInterval(30)), to: &state)

        // Ambiguous first settled observation leaves task in In Thread.
        XCTAssertEqual(
            RoutineTaskReducer.apply(.observeLinkedThreadStatus(identity: identity, update: .verified(.init(projectId: scope.projectId, threadId: "chat-1", settled: true)), at: baseDate.addingTimeInterval(60)), to: &state),
            .ignored(.ambiguousFirstThreadObservation)
        )
        XCTAssertEqual(state.task(for: identity)?.section, .inThread)

        // Unavailable lookup preserves task and surfaces unavailable status.
        RoutineTaskReducer.apply(.observeLinkedThreadStatus(identity: identity, update: .unavailable, at: baseDate.addingTimeInterval(90)), to: &state)
        XCTAssertEqual(state.task(for: identity)?.section, .inThread)
        XCTAssertEqual(state.task(for: identity)?.isLinkedThreadStatusUnavailable, true)

        // Wrong project or thread ID is rejected.
        XCTAssertEqual(RoutineTaskReducer.apply(.observeLinkedThreadStatus(identity: identity, update: .verified(.init(projectId: "other-proj", threadId: "chat-1", settled: true)), at: baseDate.addingTimeInterval(100)), to: &state), .ignored(.scopeMismatch))
        XCTAssertEqual(RoutineTaskReducer.apply(.observeLinkedThreadStatus(identity: identity, update: .verified(.init(projectId: scope.projectId, threadId: "other-chat", settled: true)), at: baseDate.addingTimeInterval(105)), to: &state), .ignored(.threadMismatch))

        // Explicit thread archive clears active handling, keeps link & local open state, and does NOT mute the task.
        RoutineTaskReducer.apply(.observeLinkedThreadStatusForThread(projectId: scope.projectId, threadId: "chat-1", update: .verified(.init(projectId: scope.projectId, threadId: "chat-1", settled: true, archived: true)), at: baseDate.addingTimeInterval(120)), to: &state)
        let afterArchive = try XCTUnwrap(state.task(for: identity))
        XCTAssertEqual(afterArchive.triageState, .open)
        XCTAssertEqual(afterArchive.section, .open)
        XCTAssertNil(afterArchive.handledVersion)
        XCTAssertEqual(afterArchive.linkedThreadId, "chat-1")
        XCTAssertFalse(afterArchive.isLinkedThreadStatusUnavailable)

        // A late launch can link an unlinked task, but cannot overwrite an existing link.
        var unlinked = RoutineTaskReducerState(scope: scope)
        for (version, revision) in [(1, "m1"), (2, "m2")] {
            let run = makeObservation(routineId: "routine-1", runId: "run-\(version)", promptPosition: version * 2,
                                      tasks: [makeFinding(key: key, title: "Booking", revision: revision)])
            RoutineTaskReducer.apply(.observeRun(run, observedAt: baseDate), to: &unlinked)
        }
        let late = RoutineTaskReducerAction.confirmThreadLaunch(identity: identity, threadId: "chat-late",
                                                               submittedVersion: 1, at: baseDate.addingTimeInterval(200))
        RoutineTaskReducer.apply(late, to: &unlinked)
        XCTAssertEqual(unlinked.task(for: identity)?.linkedThreadId, "chat-late")
        XCTAssertEqual(unlinked.task(for: identity)?.section, .open)
        XCTAssertTrue(try XCTUnwrap(unlinked.task(for: identity)).isUpdated)

        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r2", ordinal: 2, promptPosition: 3, tasks: [makeFinding(key: key, title: "Booking", dueAt: RoutineTaskDueDate.parse("2026-12-23"), revision: "m2")]), observedAt: baseDate.addingTimeInterval(180)), to: &state)
        RoutineTaskReducer.apply(.confirmThreadLaunch(identity: identity, threadId: "chat-late", submittedVersion: 1, at: baseDate.addingTimeInterval(200)), to: &state)
        let afterLateLaunch = try XCTUnwrap(state.task(for: identity))
        XCTAssertEqual(afterLateLaunch.linkedThreadId, "chat-1")
        XCTAssertNil(afterLateLaunch.handledVersion)
        XCTAssertEqual(afterLateLaunch.section, .open)
        XCTAssertTrue(afterLateLaunch.isUpdated)
    }

    func testReplayedLaunchAndStaleSnapshotsCannotUndoUserDecisions() throws {
        var state = RoutineTaskReducerState(scope: scope)
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "11111111111111d2:confirm_booking"))
        let run = makeObservation(routineId: "mail", runId: "r1", promptPosition: 1,
                                  tasks: [makeFinding(key: key, title: "Booking")])
        RoutineTaskReducer.apply(.observeRun(run, observedAt: baseDate), to: &state)
        let identity = try XCTUnwrap(state.tasksByID.keys.first)
        let launch = RoutineTaskReducerAction.confirmThreadLaunch(identity: identity, threadId: "chat",
                                                                 submittedVersion: 1, at: baseDate)
        RoutineTaskReducer.apply(launch, to: &state)
        func observe(settled: Bool, updated: String) {
            let snapshot = RoutineTaskLinkedThreadSnapshot(projectId: scope.projectId, threadId: "chat",
                                                           settled: settled, updatedAt: updated)
            RoutineTaskReducer.apply(.observeLinkedThreadStatus(identity: identity, update: .verified(snapshot),
                                                                at: baseDate), to: &state)
        }
        observe(settled: true, updated: "2026-12-21T08:01:00Z")
        XCTAssertEqual(state.task(for: identity)?.section, .inThread)
        XCTAssertEqual(state.task(for: identity)?.isLinkedThreadStatusUnavailable, true)
        observe(settled: false, updated: "2026-12-21T08:05:00Z")
        observe(settled: true, updated: "2026-12-21T08:02:00Z")
        XCTAssertEqual(state.task(for: identity)?.section, .inThread)
        observe(settled: true, updated: "2026-12-21T08:06:00Z")
        XCTAssertEqual(state.task(for: identity)?.section, .settled)
        RoutineTaskReducer.apply(.reopen(identity: identity, at: baseDate), to: &state)
        RoutineTaskReducer.apply(launch, to: &state)
        observe(settled: true, updated: "2026-12-21T08:06:00Z")
        XCTAssertEqual(state.task(for: identity)?.section, .open)
        XCTAssertEqual(state.task(for: identity)?.linkedThreadSnapshot?.settled, true)
        XCTAssertEqual(state.task(for: identity)?.linkedThreadAvailability, .available)
        XCTAssertEqual(state.task(for: identity)?.linkedThreadDisplayStatus, .settled)
    }

    func testSettledAtNewerThanUpdatedAtTransitionsOnceAndDisplayStatusMapsStates() throws {
        var state = RoutineTaskReducerState(scope: scope)
        let key = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "m10:confirm_booking"))
        let run = makeObservation(routineId: "mail", runId: "r1", promptPosition: 1,
                                  tasks: [makeFinding(key: key, title: "Booking")])
        RoutineTaskReducer.apply(.observeRun(run, observedAt: baseDate), to: &state)
        let identity = try XCTUnwrap(state.tasksByID.keys.first)
        XCTAssertNil(state.task(for: identity)?.linkedThreadDisplayStatus)

        RoutineTaskReducer.apply(.confirmThreadLaunch(
            identity: identity, threadId: "chat-1", submittedVersion: 1, assumedInitiallyUnsettled: true, at: baseDate
        ), to: &state)
        XCTAssertEqual(state.task(for: identity)?.linkedThreadDisplayStatus, .statusUnavailable)

        RoutineTaskReducer.apply(.observeLinkedThreadStatus(
            identity: identity,
            update: .verified(.init(projectId: scope.projectId, threadId: "chat-1", settled: false, status: "running", updatedAt: "2026-12-21T08:05:00Z")),
            at: baseDate
        ), to: &state)
        XCTAssertEqual(state.task(for: identity)?.linkedThreadDisplayStatus, .working)

        for (status, count, expected) in [
            ("running", 1, RoutineTaskLinkedThreadDisplayStatus.needsInput),
            ("unknown", 0, .statusUnavailable), ("completed", 0, .ready), ("failed", 0, .failed)
        ] {
            let row = T3ThreadSummary(id: "chat-1", title: "Test", status: status, projectId: scope.projectId,
                                      updatedAt: "2026-12-21T08:05:00Z", settled: false, pendingRequestCount: count)
            let snapshot = try XCTUnwrap(row.linkedThreadSnapshot(verifyingProjectId: scope.projectId))
            RoutineTaskReducer.apply(.observeLinkedThreadStatus(
                identity: identity, update: .verified(snapshot), at: baseDate
            ), to: &state)
            XCTAssertEqual(state.task(for: identity)?.linkedThreadDisplayStatus, expected)
            XCTAssertEqual(state.task(for: identity)?.section, .inThread)
        }

        // Settled with settledAt newer than updatedAt must transition once.
        let outcome = RoutineTaskReducer.apply(.observeLinkedThreadStatus(
            identity: identity,
            update: .verified(.init(projectId: scope.projectId, threadId: "chat-1", settled: true, settledAt: "2026-12-21T08:06:00Z", status: "completed", updatedAt: "2026-12-21T08:05:00Z")),
            at: baseDate.addingTimeInterval(60)
        ), to: &state)
        guard case .applied(let summary) = outcome else { return XCTFail("Expected settle to apply, got \(outcome)") }
        XCTAssertEqual(summary.settledTaskIDs, [identity])
        XCTAssertEqual(state.task(for: identity)?.section, .settled)
        XCTAssertEqual(state.task(for: identity)?.linkedThreadDisplayStatus, .settled)
    }

    func testOpenSectionSortingAndCodableRoundTrip() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = parseInstant("2026-12-22T12:00:00Z")

        var state = RoutineTaskReducerState(scope: scope)
        let kOverdue = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "m1:overdue"))
        let kSoonTime = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "m2:soon_time"))
        let kSoonDate = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "m3:soon_date"))
        let kUpdatedNoDue = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "m4:updated_no_due"))
        let kPlainNoDue = try XCTUnwrap(RoutineTaskObligationKey(rawValue: "m5:plain_no_due"))

        let findings = [
            makeFinding(itemIndex: 0, threadId: "t1", key: kPlainNoDue, title: "Plain no due", revision: "r1"),
            makeFinding(itemIndex: 1, threadId: "t2", key: kUpdatedNoDue, title: "Updated no due", revision: "r1"),
            makeFinding(itemIndex: 2, threadId: "t3", key: kSoonDate, title: "Date-only Dec 23", dueAt: RoutineTaskDueDate.parse("2026-12-23"), revision: "r1"),
            makeFinding(itemIndex: 3, threadId: "t4", key: kSoonTime, title: "Timestamp Dec 23 17:00", dueAt: RoutineTaskDueDate.parse("2026-12-23T17:00:00Z"), revision: "r1"),
            makeFinding(itemIndex: 4, threadId: "t5", key: kOverdue, title: "Overdue Dec 21", dueAt: RoutineTaskDueDate.parse("2026-12-21"), revision: "r1")
        ]
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r1", ordinal: 1, promptPosition: 1, tasks: findings), observedAt: baseDate), to: &state)
        RoutineTaskReducer.apply(.observeRun(makeObservation(routineId: "routine-1", runId: "r2", ordinal: 2, promptPosition: 3, tasks: [makeFinding(itemIndex: 0, threadId: "t2", key: kUpdatedNoDue, title: "Updated no due", revision: "r2")]), observedAt: baseDate.addingTimeInterval(60)), to: &state)

        let ordered = state.tasks(in: .open, now: now, calendar: utc).map(\.identity.obligationKey)
        XCTAssertEqual(ordered, [kOverdue, kSoonTime, kSoonDate, kUpdatedNoDue, kPlainNoDue])
        XCTAssertEqual(state.openBadgeCount, 5)

        let decoded = try JSONDecoder().decode(RoutineTaskReducerState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)
    }

    // MARK: - Helpers

    private func makeFinding(
        itemIndex: Int = 0,
        threadId: String = "11111111111111d1",
        key: RoutineTaskObligationKey,
        title: String,
        summary: String? = nil,
        dueAt: RoutineTaskDueDate? = nil,
        revision: String? = nil,
        sourceURL: URL? = nil,
        action: RoutineTaskAction = .review,
        droppedFields: [RoutineTaskDroppedField] = []
    ) -> RoutineTaskFinding {
        RoutineTaskFinding(
            itemIndex: itemIndex, threadId: threadId, key: key, title: title,
            summary: summary, dueAt: dueAt, revision: revision, sourceURL: sourceURL,
            action: action, droppedFields: droppedFields
        )
    }

    private func makeObservation(
        routineId: String,
        projectId: String? = nil,
        boundThreadId: String = "bound-thread-1",
        runId: String,
        ordinal: Int? = nil,
        promptPosition: Int,
        status: String = "completed",
        startedAt: String? = nil,
        completedAt: String? = nil,
        coverage: RoutineTaskCoverage = .complete,
        issues: [String] = [],
        tasks: [RoutineTaskFinding],
        suggestions: [RoutineTaskSuggestion] = []
    ) -> T3RoutineRunObservation {
        makeObservation(
            routineId: routineId, projectId: projectId, boundThreadId: boundThreadId,
            runId: runId, ordinal: ordinal, promptPosition: promptPosition, status: status,
            startedAt: startedAt, completedAt: completedAt,
            outcome: .extracted(RoutineTaskEnvelope(version: 1, coverage: coverage, issues: issues, tasks: tasks, suggestions: suggestions))
        )
    }

    private func makeObservation(
        routineId: String,
        projectId: String? = nil,
        boundThreadId: String = "bound-thread-1",
        runId: String,
        ordinal: Int? = nil,
        promptPosition: Int,
        status: String = "completed",
        startedAt: String? = nil,
        completedAt: String? = nil,
        outcome: T3RoutineRunObservation.Outcome
    ) -> T3RoutineRunObservation {
        T3RoutineRunObservation(
            routineId: routineId, projectId: projectId ?? scope.projectId, boundThreadId: boundThreadId,
            runId: runId, ordinal: ordinal, promptPosition: promptPosition,
            assistantPosition: promptPosition + 1, assistantItemId: "item-\(runId)",
            status: status, startedAt: startedAt, completedAt: completedAt,
            manual: false, isLatestRun: true, presentationProse: "Briefing prose.", outcome: outcome
        )
    }

    private func parseInstant(_ raw: String) -> Date {
        guard case .timestamp(let date) = RoutineTaskDueDate.parse(raw) else {
            fatalError("Invalid test timestamp: \(raw)")
        }
        return date
    }
}
