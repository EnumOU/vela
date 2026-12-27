import Foundation
import XCTest
@testable import VelaCore

final class T3ActivityTests: XCTestCase {
    private typealias Fields = [String: Any]
    private let reader = ActivityReader(instance: .init(name: "Test", baseURLString: "https://host.test/mcp"),
                                        threadId: "parent", projectId: "project", runId: "selected")

    private func item(_ position: Int, _ type: String = "tool_call", run: String = "selected",
                      source: String = "parent") -> Fields {
        ["position": position, "itemId": "id-\(position)", "sourceThreadId": source, "runId": run,
         "status": "completed", "type": type, "title": "Changed secret", "text": "secret",
         "arguments": ["token": "secret"], "link": "https://external.test/id-\(position)"]
    }

    private func page(_ items: [Fields], cursor: Int? = nil, thread: Fields = [:]) -> Fields {
        let defaults: Fields = [
            "threadId": "parent", "projectId": "project", "activeRunId": "selected", "latestRunId": "selected",
            "pendingRequestCount": 2, "pendingQuestionRequestIds": ["question"],
            "pendingBackgroundTasks": [["childThreadId": "child", "description": "secret"]],
            "link": "https://host.test/threads/parent"
        ]
        var result: Fields = [
            "thread": defaults.merging(thread) { _, value in value },
            "recentRuns": [["runId": "other", "status": "failed"], ["runId": "selected", "status": "waiting"]],
            "items": items, "hasMore": cursor != nil
        ]
        result["earlierPosition"] = cursor
        return result
    }

    private func selectedStep(_ row: Fields) async throws -> T3ActivityItem {
        let activity = try await reader.read { _ in page([row]) }
        return try XCTUnwrap(activity.items.first)
    }

    func testPreviewsRecoverToolAndSearchInputsBeforeTruncatedResults() async throws {
        var tool = item(1, "dynamic_tool")
        tool["text"] = #"{"toolName":"sample-library.find_book","input":{"query":"Vela","token":"secret"},"output":{"result":"secret"#
        tool["textTruncated"] = true
        tool["updatedAt"] = "2026-12-21T12:45:22Z"
        var search = item(2, "web_search")
        search["text"] = #"{"patterns":["camera","lens"], "results": [{"snippet":"secret"#
        search["nextTextOffset"] = 1024
        var command = item(3, "command_execution")
        command["commandInput"] = #"/bin/zsh -lc "git status -- secret""#
        command["commandOutput"] = "secret"
        command["commandDescription"] = "  Check\n   changes  "
        var calls = 0
        var activity = try await reader.read(includePreviews: true) { args in
            calls += 1
            XCTAssertNil(args["itemId"])
            if calls == 1 { return page([command, search], cursor: 2) }
            return page([tool, item(0, run: "other")])
        }
        let previews = activity.items.compactMap(\.preview)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(previews.map(\.summary), ["Vela", "camera · lens", "Check changes"])
        XCTAssertEqual(previews.map(\.toolName), ["sample-library · find_book", "web_search", "git"])
        XCTAssertEqual(previews.first?.updatedAt, "2026-12-21T12:45:22Z")
        XCTAssertFalse(String(describing: activity).contains("secret"))
        activity.clearStepPreviews()
        XCTAssertEqual(activity.items.count, 3)
        XCTAssertTrue(activity.items.allSatisfy { $0.preview == nil })
        let chat = try await reader.read(latestOnly: true, includePreviews: true) { _ in page([tool]) }
        XCTAssertNil(chat.items.first?.preview)
    }

    func testCommandPreviewPreservesExecutableNameWithoutArgumentsOrOutput() async throws {
        var row = item(1, "command_execution")
        row["commandInput"] = #"/bin/zsh -lc "/usr/bin/python3.12 script.py secret""#
        row["title"] = "python3.12 script.py secret"
        let activity = try await reader.read(includePreviews: true) { _ in page([row]) }
        XCTAssertEqual(activity.items.first?.preview?.toolName, "python3.12")
        XCTAssertNil(activity.items.first?.preview?.summary)
        XCTAssertFalse(String(describing: activity).contains("secret"))
    }

    func testPreviewFallbacksExcludePayloadsAndBoundLabels() async throws {
        var rows = [item(1, "dynamic_tool"), item(2, "mcp_tool_call"), item(3, "tool_call"),
                    item(4, "command"), item(5, "file_search"), item(6, "reasoning"), item(7, "unknown")]
        for index in rows.indices { rows[index]["title"] = nil }
        rows[0]["text"] = #"{"toolName":"mcp__stocks__lookup","input":{"html":"secret"#
        rows[1]["text"] = #"{"server":"shop","tool":"read","arguments":{"url":"https://shop.test/a?token=secret"}}"#
        rows[2]["text"] = #"{"output":{"toolName":"secret","query":"secret"}}"#
        rows[3]["text"] = "$ swift test --filter secret\nsecret"
        rows[4]["text"] = #"{"pattern":""# + String(repeating: "a", count: 150) + #""}"#
        rows[5]["title"] = "secret"
        let activity = try await reader.read(includePreviews: true) { _ in page(rows) }
        let previews = activity.items.compactMap(\.preview)
        XCTAssertEqual(previews.map(\.toolName), ["stocks · lookup", "shop · read", nil, "swift", "file_search", nil, nil])
        XCTAssertEqual(previews.map(\.summary), [nil, "shop.test", nil, "swift test", String(repeating: "a", count: 119) + "…", nil, nil])
        XCTAssertFalse(String(describing: activity).contains("secret"))
    }

    func testStepDetailReadsOnlySelectedItemAndJoinsCommandPages() async throws {
        var row = item(8, "command_execution", source: "child")
        row["status"] = "running"
        row["title"] = "Check inventory"
        row["commandDescription"] = "Count available products"
        row["commandInput"] = "count"
        row["commandOutput"] = "12"
        row["text"] = "$ count\n12"
        row["nextTextOffset"] = 10
        let step = try await selectedStep(row)
        XCTAssertFalse(String(describing: step).contains("inventory"))
        var offsets: [Int] = []
        let detail = try await reader.detail(for: step) { args in
            XCTAssertEqual(args["view"] as? String, "activity")
            XCTAssertEqual(args["threadId"] as? String, "parent")
            XCTAssertEqual(args["itemId"] as? String, "id-8")
            offsets.append(try XCTUnwrap(args["textOffset"] as? Int))
            row["status"] = "completed"
            if offsets.count == 2 {
                row["commandDescription"] = nil
                row["commandInput"] = ""
                row["commandOutput"] = " items"
                row["text"] = " items"
                row["nextTextOffset"] = nil
            }
            return page([row])
        }
        XCTAssertEqual(offsets, [0, 10])
        XCTAssertEqual(detail.title, "Check inventory")
        XCTAssertEqual(detail.item.status, "completed")
        XCTAssertEqual(detail.sections.map(\.kind), [.details, .command, .output])
        XCTAssertEqual(detail.sections.map(\.text), ["Count available products", "count", "12 items"])
        XCTAssertFalse(detail.isTruncated)
        XCTAssertFalse(String(describing: detail).contains("secret"))
    }

    func testSearchToolAndGenericStepDetails() async throws {
        var row = item(2, "web_search")
        row["title"] = "Web search"
        row["text"] = #"{"patterns":["camera","lens"],"results":[{"title":"Shop","url":"https://shop.test","snippet":"Available"}]}"#
        let search = try await selectedStep(row)
        let detail = try await reader.detail(for: search) { _ in page([row]) }
        XCTAssertNil(detail.title)
        XCTAssertEqual(detail.sections.map(\.kind), [.queries, .results])
        XCTAssertEqual(detail.sections.map(\.text), ["camera\nlens", "Shop\nhttps://shop.test\nAvailable"])

        row["type"] = "dynamic_tool"
        row["title"] = "lookup"
        row["text"] = #"{"toolName":"lookup","input":{"id":3},"output":"Available"}"#
        let tool = try await selectedStep(row)
        XCTAssertEqual(tool.title, "Tool call")
        let call = try await reader.detail(for: tool) { _ in page([row]) }
        XCTAssertNil(call.title)
        XCTAssertEqual(call.sections.map(\.kind), [.details, .input, .output])
        XCTAssertEqual(call.sections.last?.text, "Available")

        row["type"] = "new_event"
        row["title"] = "Inventory update"
        row["text"] = "Ready"
        let event = try await selectedStep(row)
        let generic = try await reader.detail(for: event) { _ in page([row]) }
        XCTAssertEqual(generic.title, "Inventory update")
        XCTAssertEqual(generic.sections.map(\.text), ["Ready"])
        row["title"] = NSNull()
        row["text"] = NSNull()
        let empty = try await reader.detail(for: event) { _ in page([row]) }
        XCTAssertTrue(empty.sections.isEmpty)
        XCTAssertNil(empty.title)
    }

    func testFileSearchAndPlainTextCommandDetails() async throws {
        var row = item(2, "file_search")
        row["text"] = #"{"pattern":"count","results":[{"fileName":"stock.txt","line":2,"column":3,"preview":"count = 1"}]}"#
        let search = try await selectedStep(row)
        let detail = try await reader.detail(for: search) { _ in page([row]) }
        XCTAssertEqual(detail.sections.map(\.text), ["count", "stock.txt:2:3\ncount = 1"])

        row["type"] = "command"
        row["text"] = "$ count\n1"
        row["textTruncated"] = true
        let command = try await selectedStep(row)
        let result = try await reader.detail(for: command) { _ in page([row]) }
        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(result.sections.map(\.text), ["$ count\n1"])
    }

    func testDetailRejectsUnrelatedStepsAndForeignContinuations() async throws {
        let row = item(2)
        let step = try await selectedStep(row)
        for response in [page([item(3)]), page([item(2, run: "other")]), page([item(2, source: "other")]),
                         page([item(2, "user_message")]), page([item(2, "error")]), page([row, row]),
                         page([row], thread: ["projectId": "foreign"]), page([row], thread: ["threadId": "other"])] {
            do {
                _ = try await reader.detail(for: step) { args in
                    if args["textOffset"] as? Int == 0 {
                        var first = row
                        first["nextTextOffset"] = 6
                        return page([first])
                    }
                    return response
                }
                XCTFail("Accepted an unverified continuation")
            } catch T3MCPError.invalidResponse { }
        }
    }

    func testDetailStopsAtPageLimitAndDoesNotMixVersions() async throws {
        var row = item(2)
        row["text"] = "part"
        let step = try await selectedStep(row)
        var calls = 0
        let result = try await reader.detail(for: step) { _ in
            calls += 1
            row["nextTextOffset"] = 4 * calls
            return page([row])
        }
        XCTAssertEqual(calls, ActivityReader.maxPages)
        XCTAssertTrue(result.isTruncated)
        let stalled = try await reader.detail(for: step) { _ in page([row]) }
        XCTAssertTrue(stalled.isTruncated)
        XCTAssertEqual(stalled.sections.first?.text, "part")
        let changed = try await reader.detail(for: step) { args in
            let offset = try XCTUnwrap(args["textOffset"] as? Int)
            row["nextTextOffset"] = offset + 4
            row["updatedAt"] = "version-\(offset)"
            return page([row])
        }
        XCTAssertTrue(changed.isTruncated)
        XCTAssertEqual(changed.sections.first?.text, "part")
    }

    func testReadsOnlyParentAndOrdersDistinctRunEvidence() async throws {
        var calls = 0
        let result = try await reader.read { args in
            calls += 1
            XCTAssertEqual(args["threadId"] as? String, "parent")
            XCTAssertEqual(args["view"] as? String, "activity")
            XCTAssertNil(args["itemId"])
            if calls == 1 {
                XCTAssertNil(args["beforePosition"])
                return page([item(8, "assistant_message"), item(7, run: "other"), item(6)], cursor: 6)
            }
            XCTAssertEqual(args["beforePosition"] as? Int, 6)
            var linked = item(3, "file_change")
            linked["link"] = "https://host.test/items/id-3"
            return page([item(6), item(5, source: "child"), linked, item(1, "user_message")])
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result.items.map(\.position), [3, 5, 6])
        XCTAssertEqual(result.items.map(\.sourceThreadId), ["parent", "child", "parent"])
        XCTAssertEqual(result.items.map(\.title), ["File operation", "Tool call", "Tool call"])
        XCTAssertEqual(result.items.compactMap(\.evidenceURL).map(\.absoluteString), ["https://host.test/items/id-3"])
        XCTAssertFalse(String(describing: result).contains("secret"))
        XCTAssertEqual(result.coverage, .complete)
        XCTAssertEqual(result.runStatus, "waiting")
        XCTAssertEqual(result.pendingQuestionRequestIds, ["question"])
        XCTAssertEqual(result.pendingRequestCount, 2)
        XCTAssertEqual(result.pendingWorkCount, 1)
        XCTAssertEqual(result.link?.absoluteString, "https://host.test/threads/parent")
    }

    func testUnknownAndUnscopedItemsPreserveSafeURLValidation() async throws {
        var unknown = item(4, "secret")
        unknown["status"] = "secret"
        unknown["link"] = "https://host.test/items/id-4?token=secret"
        var unscoped = item(2)
        unscoped["runId"] = NSNull()
        let result = try await reader.read { _ in
            page([unscoped, unknown], thread: ["activeRunId": "other", "link": "https://secret@host.test/parent"])
        }
        XCTAssertEqual(result.coverage, .partial)
        XCTAssertEqual(result.items.map(\.title), ["Activity"])
        XCTAssertEqual(result.items.first?.status, "unknown")
        XCTAssertNil(result.pendingRequestCount)
        XCTAssertNil(result.pendingWorkCount)
        XCTAssertEqual(result.pendingQuestionRequestIds, [])
        XCTAssertNil(result.link)
        XCTAssertFalse(String(describing: result).contains("secret"))
    }

    func testCapsPaginationToMaxPages() async throws {
        var calls = 0
        let result = try await reader.read { args in
            calls += 1
            let pos = 100 - calls * 10
            return page([item(pos)], cursor: pos - 1)
        }
        XCTAssertEqual(calls, ActivityReader.maxPages)
        XCTAssertEqual(result.items.count, ActivityReader.maxPages)
        XCTAssertEqual(result.coverage, .partial)
    }

    func testUnavailableAndIncompleteResponses() async throws {
        for rows in [[], [item(1, "assistant_message")]] {
            let result = try await reader.read { _ in page(rows) }
            XCTAssertEqual(result.coverage, .unavailable)
            XCTAssertTrue(result.items.isEmpty)
        }
        let unsupported = try await reader.read { _ in throw T3MCPError.toolError("Unsupported activity view") }
        XCTAssertEqual(unsupported.coverage, .unavailable)
        let missing = try await reader.read { _ in page([item(1, run: "other")]) }
        XCTAssertEqual(missing.coverage, .partial)
        XCTAssertTrue(missing.items.isEmpty)
        var calls = 0
        let stalled = try await reader.read { _ in
            calls += 1
            return page([item(3)], cursor: 3)
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(stalled.coverage, .partial)
        XCTAssertEqual(stalled.items.count, 1)
    }

    func testDecreasingCursorTakesPrecedenceAndKeepsEvidenceOnDisconnect() async throws {
        var newest = page([item(8)], cursor: 7)
        newest["hasMore"] = false
        let result = try await reader.read { arguments in
            if arguments["beforePosition"] == nil { return newest }
            XCTAssertEqual(arguments["beforePosition"] as? Int, 7)
            var failure = item(6, "file_change")
            failure["status"] = "failed"
            let change = item(5, "file_change")
            return page([failure, change])
        }
        XCTAssertEqual(result.items.map(\.position), [5, 6, 8])
        let partial = try await reader.read { arguments in
            if arguments["beforePosition"] == nil { return newest }
            throw URLError(.timedOut)
        }
        XCTAssertEqual(partial.coverage, .partial)
        XCTAssertEqual(partial.items.map(\.position), [8])
    }

    func testExplicitEmptyActivityAndNativeLinkValidation() async throws {
        let url = "t3-thread://v2/\(UUID().uuidString)/parent"
        for (link, allowed) in [("[Open](\(url))", true), (url, true), (url + "/other", false),
                                (url + "?token=hidden", false), ("javascript:alert(1)", false)] {
            let result = try await reader.read { _ in
                var empty = page([], thread: ["link": link])
                empty["view"] = "activity"
                return empty
            }
            XCTAssertEqual(result.coverage, .complete)
            XCTAssertTrue(result.items.isEmpty)
            XCTAssertEqual(result.link?.absoluteString, allowed ? url : nil)
        }
    }

    func testLiveApprovalPreviewIsScopedAndIncludesThreadMode() async throws {
        var request = item(8, "approval_request")
        request["text"] = "Allow the connected server to use its energy preferences tool for this request?"
        request["status"] = "waiting"
        var other = item(4, "approval_request", source: "child")
        other["status"] = "waiting"
        var calls = 0
        let result = try await reader.read(latestOnly: true) { args in
            calls += 1
            XCTAssertEqual(args["limit"] as? Int, 20)
            XCTAssertGreaterThan(args["maxCharsPerItem"] as? Int ?? 0, 80)
            return page([item(1, "approval_request"), item(3), other, request], cursor: 1,
                        thread: ["runtimeMode": "approval-required"])
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result.coverage, .partial)
        XCTAssertEqual(result.runtimeMode, .approvalRequired)
        XCTAssertEqual(result.pendingApprovals.map(\.position), [8])
        XCTAssertEqual(result.items.compactMap(\.approvalText), [try XCTUnwrap(request["text"] as? String)])
        XCTAssertFalse(String(describing: result).contains("secret"))

        request["textTruncated"] = true
        let shortened = try await reader.read { _ in page([request], thread: ["runtimeMode": "full-access"]) }
        XCTAssertEqual(shortened.runtimeMode, .fullAccess)
        XCTAssertTrue(shortened.pendingApprovals.first?.approvalText?.hasSuffix("…") == true)
        for override: Fields in [["pendingRequestCount": 0], ["pendingRequestCount": 1],
                                 ["activeRunId": "other"], ["activeRunId": NSNull()]] {
            let stale = try await reader.read { _ in page([request], thread: override) }
            XCTAssertTrue(stale.pendingApprovals.isEmpty)
        }
    }

    func testHostedReviewLinkMustMatchThreadAndEnvironmentPath() async throws {
        let host = "https://app.t3.codes"
        let path = "/threads/\(UUID().uuidString)/mcp%3Alaunch%3Aabc"
        let reader = ActivityReader(instance: reader.instance, threadId: "mcp:launch:abc",
                                    projectId: "project", runId: "selected")
        for link in [host + path, "[Review](\(host + path))", host + path + "?other",
                     host + path + "/extra", host + path + "xyz", host + ":444" + path,
                     host + ".example.org" + path, "http://app.t3.codes" + path,
                     host + "/threads/invalid/mcp%3Alaunch%3Aabc"] {
            let result = try await reader.read { _ in
                page([], thread: ["threadId": reader.threadId, "link": link])
            }
            if link == host + path || link.hasPrefix("[Review]") {
                XCTAssertEqual(result.link?.absoluteString, host + path)
            } else {
                XCTAssertNil(result.link, link)
            }
        }
    }

    func testFullThreadWithNoBackgroundTasksAndReducedMetadata() {
        var metadata: Fields = ["activeRunId": NSNull(), "latestRunId": "r", "projectId": "p",
                                "threadId": "t", "pendingRequestCount": 0, "runCount": 1, "itemCount": 2]
        let payload: Fields = ["thread": metadata, "hasMore": false, "earlierPosition": 20, "items": [
            ["type": "tool_call", "text": "never include this in chat", "role": "assistant"],
            ["type": "assistant_message", "text": "Answer"]
        ]]
        let detail = T3MCPClient.parseThreadDetail(threadId: "t", dict: payload)
        XCTAssertEqual(detail.messages.map(\.text), ["Answer"])
        XCTAssertEqual(detail.earlierPosition, 20)
        XCTAssertEqual(detail.pendingWorkCount, 0)
        metadata.removeValue(forKey: "runCount")
        XCTAssertNil(T3MCPClient.pendingWork(in: metadata))
        metadata["pendingBackgroundTasks"] = "unparseable"
        XCTAssertNil(T3MCPClient.pendingWork(in: metadata))
    }

    func testRejectsCrossScopePaginationAndPropagatesFailures() async throws {
        for key in ["projectId", "threadId"] {
            do {
                _ = try await reader.read { args in
                    args["beforePosition"] == nil ? page([item(3)], cursor: 3) : page([], thread: [key: "foreign"])
                }
                XCTFail("Accepted foreign page")
            } catch T3MCPError.invalidResponse { }
        }
        do {
            _ = try await reader.read { _ in throw URLError(.timedOut) }
            XCTFail("Ignored transport failure")
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        do {
            _ = try await reader.read { _ in throw T3MCPError.toolError("Access denied") }
            XCTFail("Ignored authorization failure")
        } catch T3MCPError.toolError { }
    }
}
