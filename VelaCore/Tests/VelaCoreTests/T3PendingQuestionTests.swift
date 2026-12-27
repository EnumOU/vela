import XCTest
@testable import VelaCore

final class T3PendingQuestionTests: XCTestCase {
    typealias Fields = [String: Any]
    private let request = PendingQuestionRequest(
        instance: .init(name: "Offline", baseURLString: "https://offline.invalid/mcp"),
        threadId: "thread", projectId: "project", runId: "run", requestId: "request")
    private let choice: Fields = ["id": "color", "header": "Theme", "question": "Which color?",
                                  "options": [["label": "Blue", "description": "Ocean"]],
                                  "allowCustomAnswer": false, "multiSelect": false]
    private let free: Fields = ["id": "note", "header": "Details", "question": "Anything else?",
                                "options": [], "initialAnswer": "Default", "required": false]
    private let answers = ["color": "Blue", "note": "No changes"]
    private var payload: Fields { ["requestId": "request", "questions": [choice, free]] }

    private func read() async throws -> T3PendingQuestion {
        try await request.read { name, args in
            XCTAssertEqual(name, "t3_pending_request")
            XCTAssertEqual(args as? [String: String], ["threadId": "thread", "requestId": "request", "action": "read"])
            return self.payload
        }
    }

    func testReadsAndRespondsInSingleCallEach() async throws {
        var readCalls: [String] = []
        let question = try await request.read { name, args in
            readCalls.append(args["action"] as? String ?? name)
            XCTAssertEqual(name, "t3_pending_request")
            XCTAssertEqual(args as? [String: String], ["threadId": "thread", "requestId": "request", "action": "read"])
            return self.payload
        }
        XCTAssertEqual(readCalls, ["read"])
        XCTAssertEqual(question.prompts.map(\.text), ["Which color?", "Anything else?"])
        XCTAssertEqual(question.prompts.first?.options, ["Blue"])

        var respondCalls: [String] = []
        try await request.respond(question, answers: answers) { name, args in
            respondCalls.append(args["action"] as? String ?? name)
            XCTAssertEqual(name, "t3_pending_request")
            XCTAssertEqual(args["threadId"] as? String, "thread")
            XCTAssertEqual(args["requestId"] as? String, "request")
            XCTAssertEqual(args["answers"] as? [String: String], self.answers)
            return ["sequence": 123]
        }
        XCTAssertEqual(respondCalls, ["respond"])
    }

    func testAcceptsExtraFieldsInQuestionPayloadPromptsAndReceipt() async throws {
        let extendedChoice: Fields = [
            "id": "color", "question": "Which color?",
            "options": [["label": "Blue", "preview": "#00f", "value": "blue"]],
            "allowCustomAnswer": false, "placeholder": "Pick one"
        ]
        let extendedPayload: Fields = [
            "requestId": "request",
            "threadId": "thread",
            "status": "pending",
            "questions": [extendedChoice]
        ]
        let question = try await request.read { _, _ in extendedPayload }
        XCTAssertEqual(question.prompts.count, 1)
        XCTAssertEqual(question.prompts[0].header, "")
        XCTAssertEqual(question.prompts[0].options, ["Blue"])
        XCTAssertEqual(question.prompts[0].optionDescriptions, [""])

        try await request.respond(question, answers: ["color": "Blue"]) { _, _ in
            ["sequence": 42, "requestId": "request", "status": "answered"]
        }
    }

    func testRejectsUnsupportedApprovalOrMalformedRead() async throws {
        for change: Fields in [["kind": "approval"], ["requestId": "other"], ["questions": []],
                               ["questions": [choice, choice]], ["questions": [["id": "approval"]]],
                               ["questions": [choice.merging(["multiSelect": true]) { _, new in new }]]] {
            do {
                _ = try await request.read { _, _ in
                    self.payload.merging(change) { _, value in value }
                }
                XCTFail("Accepted unsupported request")
            } catch T3MCPError.invalidResponse {}
        }
    }

    func testRejectsIncompleteExtraOrInvalidAnswersWithoutCallingServer() async throws {
        let question = try await read()
        for input in [[:], ["color": "Blue"], ["color": "Blue", "note": "  "],
                      ["color": "Red", "note": "OK"], ["color": "Blue", "note": "OK", "extra": "Yes"]] {
            do {
                try await request.respond(question, answers: input) { _, _ in XCTFail("Unexpected call"); return [:] }
                XCTFail("Accepted invalid answers")
            } catch T3MCPError.invalidResponse {}
        }
    }

    func testUnknownReceiptNeverConfirmsOrRetries() async throws {
        let question = try await read()
        for receipt: Fields in [[:], ["ok": true], ["sequence": true], ["sequence": -1],
                                ["sequence": "12"], ["sequence": 7, "error": "expired"]] {
            var writes = 0
            do {
                try await request.respond(question, answers: answers) { _, _ in
                    writes += 1
                    return receipt
                }
                XCTFail("Confirmed an unknown receipt")
            } catch T3MCPError.invalidResponse {}
            XCTAssertEqual(writes, 1)
        }
    }
}
