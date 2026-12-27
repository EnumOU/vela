import XCTest
@testable import VelaCore

final class RunProgressTests: XCTestCase {
    private let key = T3RunKey(serverID: UUID(), projectId: "p", threadId: "t", runId: "r")
    private var watch: WatchedThread {
        WatchedThread(instanceId: key.serverID, instanceName: "Demo", threadId: "t",
                      title: "Test", baselineRunId: "old", expectedRunId: "r")
    }

    private func detail(latest: String? = "r", project: String = "p") -> T3ThreadDetail {
        T3ThreadDetail(threadId: "t", title: nil, status: "completed", latestRunId: latest,
                       messages: [
                        .init(role: "assistant", text: "Result", runId: "r"),
                        .init(role: "user", text: "Next"),
                        .init(role: "assistant", text: "Other", runId: "next"),
                        .init(role: "assistant", text: "Unscoped")
                       ], projectId: project)
    }

    func testCompletionRequiresBothCountsAndTerminalStateSurvivesReordering() {
        var run = T3RunProgress(key: key)
        XCTAssertEqual(run.phase, .accepted)
        for (requests, work) in [(nil, 0), (0, nil), (0, 2), (-1, 0)] as [(Int?, Int?)] {
            run.update(status: "completed", pendingQuestionRequestIds: [],
                       pendingRequestCount: requests, pendingWorkCount: work)
            XCTAssertFalse(run.isTerminal)
            XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: detail(),
                                                          language: .englishUS, progress: run))
        }
        run.update(status: "completed", pendingQuestionRequestIds: [], pendingRequestCount: 0, pendingWorkCount: 0)
        XCTAssertEqual(run.phase, .complete)
        XCTAssertTrue(run.isTerminal)
        let final = run
        run.disconnected()
        run.update(status: "running", pendingQuestionRequestIds: ["q"], pendingRequestCount: 1, pendingWorkCount: 1)
        XCTAssertEqual(run, final)
    }

    func testPendingInputAndDisconnectKeepWatchOpen() {
        var run = T3RunProgress(key: key)
        run.update(status: "completed", pendingQuestionRequestIds: ["q"], pendingRequestCount: 1, pendingWorkCount: 2)
        XCTAssertEqual(run.phase, .awaitingInput)
        XCTAssertEqual(ThreadWatcherEvaluator.evaluate(watched: watch, detail: detail(),
                                                       language: .englishUS, progress: run)?.isDoneWatching, false)
        run.disconnected()
        XCTAssertTrue(run.isStale)
        XCTAssertEqual(run.pendingQuestionRequestIds, ["q"])
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: detail(), language: .englishUS, progress: run))
        run.update(status: "completed", pendingQuestionRequestIds: [], pendingRequestCount: 0, pendingWorkCount: 1)
        XCTAssertFalse(run.isStale)
        XCTAssertEqual(run.phase, .running)
        run.update(status: "accepted", pendingQuestionRequestIds: [], pendingRequestCount: nil, pendingWorkCount: nil)
        XCTAssertEqual(run.phase, .running)
        XCTAssertEqual(run.pendingWorkCount, 1)
    }

    func testReducedMetadataNeverConvertsPendingWorkOrSilenceIntoSuccess() {
        var reduced = T3ThreadDetail(threadId: "t", title: nil, status: "completed", latestRunId: "r",
            messages: [.init(role: "assistant", text: "Result", runId: "r")])
        XCTAssertEqual(ThreadWatcherEvaluator.evaluate(watched: watch, detail: reduced,
                                                        language: .englishUS)?.spokenSummary, "Result")
        reduced.pendingWorkCount = 1
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: reduced, language: .englishUS))
        reduced.pendingWorkCount = nil
        reduced.pendingQuestionRequestIds = ["q"]
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: reduced, language: .englishUS))
        let silent = T3ThreadDetail(threadId: "t", title: nil, status: "idle", latestRunId: "r", messages: [])
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: silent, language: .englishUS))
        let waiting = T3ThreadDetail(threadId: "t", title: nil, status: "waiting", latestRunId: "r", messages: [])
        XCTAssertEqual(ThreadWatcherEvaluator.evaluate(watched: watch, detail: waiting,
                                                      language: .englishUS)?.isDoneWatching, false)
    }

    func testOlderRunUsesOnlyItsOwnStatusAndReply() throws {
        var run = T3RunProgress(key: key)
        run.update(status: "completed", pendingQuestionRequestIds: [], pendingRequestCount: 0, pendingWorkCount: 0)
        let newer = detail(latest: "next")
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: newer, language: .englishUS))
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: detail(latest: nil), language: .englishUS))
        XCTAssertEqual(ThreadWatcherEvaluator.evaluate(watched: watch, detail: detail(),
                                                       language: .englishUS)?.spokenSummary, "Result")
        let announcement = try XCTUnwrap(ThreadWatcherEvaluator.evaluate(watched: watch, detail: newer,
                                                                          language: .englishUS, progress: run))
        XCTAssertEqual(announcement.spokenSummary, "Result")
        XCTAssertEqual(announcement.watched.baselineRunId, "r")
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: announcement.watched, detail: newer,
                                                      language: .englishUS, progress: run))
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watch, detail: detail(project: "other"),
                                                      language: .englishUS, progress: run))
        var other = watch
        other.expectedRunId = "next"
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: other, detail: newer, language: .englishUS, progress: run))
    }

    func testStoppedRunDoesNotBorrowNewerSuccess() {
        for (status, phase) in [("failed", T3RunProgress.Phase.failed), ("cancelled", .interrupted)] {
            var run = T3RunProgress(key: key)
            run.update(status: status, pendingQuestionRequestIds: [], pendingRequestCount: nil, pendingWorkCount: nil)
            XCTAssertEqual(run.phase, phase)
            XCTAssertTrue(run.isTerminal)
            let result = ThreadWatcherEvaluator.evaluate(watched: watch, detail: detail(latest: "next"),
                                                          language: .englishUS, progress: run)
            XCTAssertEqual(result?.isDoneWatching, true)
            XCTAssertEqual(result?.watched.lastKnownStatus, phase == .failed ? "failed" : "interrupted")
        }
    }
}
