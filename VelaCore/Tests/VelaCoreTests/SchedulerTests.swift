import Foundation
import XCTest
@testable import VelaCore

final class SchedulerTests: XCTestCase {
    // Synthetic list response, including a task created outside Vela. No prompts are requested.
    private let inventory = #"""
    {"tasks":[
      {"scheduledTaskId":"active","projectId":"p","title":"Active","boundThreadId":"thread","enabled":true,
       "schedule":{"type":"fixed_time","timeOfDay":"08:45","weekdays":[1,3],"timeZone":"Europe/Tallinn"},
       "lastRunStatus":"succeeded","lastRunAt":"2026-12-07T06:45:00Z","nextRunAt":"2026-12-09T06:45:00Z"},
      {"scheduledTaskId":"external","projectId":"p","title":"Created in T3","enabled":true,
       "schedule":{"type":"webhook","signature":null},"lastRunStatus":"never","nextRunAt":null},
      {"scheduledTaskId":"paused","projectId":"p","title":"Paused","enabled":false,
       "schedule":{"type":"interval","everyMs":600000},"lastRunStatus":"running"},
      {"scheduledTaskId":"blocked","projectId":"p","title":"Blocked","enabled":true,
       "schedule":{"type":"interval","everyMs":60000},"blockedByPolicy":"Administrator policy"},
      {"scheduledTaskId":"failed","projectId":"p","title":"Failed","enabled":true,
       "schedule":{"type":"fixed_time","timeOfDay":"13:15"},"timeZone":"UTC","lastRunStatus":"failed"},
      {"scheduledTaskId":"once","projectId":"p","title":"Once","enabled":false,
       "schedule":{"type":"once","runAt":"2026-12-08T10:00:00Z"}},
      {"scheduledTaskId":"unknown","projectId":"p","title":"New trigger","schedule":{"type":"future"}}
    ]}
    """#

    func testInventoryPreservesIndependentStates() throws {
        let payload = try JSONSerialization.jsonObject(with: Data(inventory.utf8))
        let rows = try T3MCPClient.parseScheduledRoutineList(payload, projectId: "p")
        XCTAssertEqual(rows.map(\.id), ["active", "external", "paused", "blocked", "failed", "once", "unknown"])
        guard rows.count == 7 else { return }
        XCTAssertTrue(rows.allSatisfy { $0.prompt == nil && $0.projectId == "p" })
        XCTAssertEqual(rows[0].boundThreadId, "thread")
        XCTAssertEqual(rows[0].timeZone, "Europe/Tallinn")
        XCTAssertEqual(rows[0].lastRunAt, "2026-12-07T06:45:00Z")
        XCTAssertEqual(rows[0].nextRunAt, "2026-12-09T06:45:00Z")
        XCTAssertEqual(rows[1].lastRunStatus, "never")
        XCTAssertNil(rows[1].lastRunAt)
        XCTAssertEqual(rows[2].enabledState, false)
        XCTAssertEqual(rows[2].lastRunStatus, "running")
        XCTAssertEqual(rows[3].enabledState, true)
        XCTAssertEqual(rows[3].blockedByPolicy, "Administrator policy")
        XCTAssertEqual(rows[4].lastRunStatus, "failed")
        XCTAssertEqual(rows[4].timeZone, "UTC")
        XCTAssertEqual(rows[5].schedule.runAt, "2026-12-08T10:00:00Z")
        XCTAssertEqual(rows[6].schedule.type, .unknown)
        XCTAssertNil(rows[6].enabledState)
        XCTAssertNil(rows[6].lastRunStatus)
        XCTAssertNil(rows[6].timeZone)
        XCTAssertNil(rows[6].nextRunAt)
    }

    func testInvalidInventoryCannotMasqueradeAsEmptyOrPartial() throws {
        let row = ["scheduledTaskId": "a", "projectId": "p", "prompt": "Do not expose"]
        let valid = try T3MCPClient.parseScheduledRoutineList(["tasks": [row]], projectId: "p")
        XCTAssertNil(valid.first?.prompt)
        XCTAssertFalse(valid.first?.title.contains("Do not expose") ?? true)
        XCTAssertEqual(try T3MCPClient.parseScheduledRoutineList(["tasks": []], projectId: "p"), [])
        let invalid: [Any] = [
            [:], ["tasks": "bad"], ["tasks": [row, row]], ["tasks": [row, [:]]],
            ["tasks": [["scheduledTaskId": "a"]]],
            ["tasks": [row, ["scheduledTaskId": "b", "projectId": "other"]]],
            ["tasks": [["scheduledTaskId": "a", "projectId": "p", "enabled": 1]]]
        ]
        for payload in invalid {
            XCTAssertThrowsError(try T3MCPClient.parseScheduledRoutineList(payload, projectId: "p"))
        }
    }
}
