import Foundation
import os
import XCTest
@testable import VelaCore

final class T3RunControlTests: XCTestCase {
    func testInterruptReceiptsAndLostResponse() async throws {
        for (scenario, expected): (String, T3RunOutcome) in [
            ("interrupt_requested", .interruptRequested), ("interrupted", .stopped),
            ("no_active_run", .stale), ("completed", .stale), ("wrong-receipt", .unconfirmed),
            ("timeout", .unconfirmed), ("expired-session", .unconfirmed)
        ] {
            try await check(.interrupt, scenario, expected)
        }
    }

    func testServerErrorsMapDirectlyToRunOutcomes() async throws {
        try await check(.interrupt, "error-stale", .stale)
        try await check(.steer("redirect"), "error-read-only", .unsupported)
        try await check(.interrupt, "error-archived", .unsupported)
        try await check(.steer("redirect"), "denied", .rejected)
    }

    func testSteerOnlyAndNoFallback() async throws {
        for (scenario, expected): (String, T3RunOutcome) in [
            ("steered", .steered), ("queued", .queued), ("denied", .rejected),
            ("started", .unconfirmed), ("wrong-receipt", .unconfirmed)
        ] {
            try await check(.steer("redirect"), scenario, expected)
        }
    }

    func testUnscopedHostDoesNotReceiveControls() async throws {
        for action in [T3RunAction.interrupt, .steer("redirect")] {
            try await check(action, "no-run-target", .unsupported, writes: 0)
        }
    }

    func testRunControlSupportCachesToolsListPerSessionAndClearsOnReset() async throws {
        let scenario = "interrupted"
        let host = "cache-" + UUID().uuidString.lowercased() + ".invalid"
        let server = T3InstanceConfig(name: "cache", baseURLString: "https://\(host)/mcp", authMode: .bearerToken)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ControlTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let auth = T3OAuthClient(secretStore: InMemorySecretStore(), session: session)
        try auth.saveBearerToken(scenario, for: server.id)
        let client = T3MCPClient(instance: server, oauthClient: auth, session: session)

        let first = try await client.runControlSupport()
        let second = try await client.runControlSupport()
        XCTAssertTrue(first.steer && first.interrupt)
        XCTAssertTrue(second.steer && second.interrupt)

        let outcome = try await client.controlRun(threadId: "t", projectId: "p", runId: "r",
                                                  action: .interrupt, clientRequestId: "key")
        XCTAssertEqual(outcome, .stopped)

        let callsBeforeReset = ControlTransport.takeCalls(host)
        XCTAssertEqual(callsBeforeReset.map(\.0), ["tools/list", "t3_thread_interrupt"])

        await client.resetSession()
        let afterReset = try await client.runControlSupport()
        XCTAssertTrue(afterReset.steer && afterReset.interrupt)
        let callsAfterReset = ControlTransport.takeCalls(host)
        XCTAssertEqual(callsAfterReset.map(\.0), ["tools/list"])
    }

    func testInitializeReportsConfiguredClientInfo() async throws {
        let host = "clientinfo-" + UUID().uuidString.lowercased() + ".invalid"
        let server = T3InstanceConfig(name: "ClientInfo", baseURLString: "https://\(host)/mcp", authMode: .bearerToken)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ControlTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let auth = T3OAuthClient(secretStore: InMemorySecretStore(), session: session)
        try auth.saveBearerToken("clientinfo", for: server.id)

        let client = T3MCPClient(
            instance: server,
            oauthClient: auth,
            session: session,
            clientName: "vela-ios",
            clientVersion: "0.1.0"
        )
        try await client.ensureInitialized()

        let info = ControlTransport.takeClientInfo(host)
        XCTAssertEqual(info?["name"], "vela-ios")
        XCTAssertEqual(info?["version"], "0.1.0")
    }

    private func check(_ action: T3RunAction, _ scenario: String, _ expected: T3RunOutcome,
                       writes: Int = 1) async throws {
        let host = scenario + "-" + UUID().uuidString.lowercased() + ".invalid"
        let server = T3InstanceConfig(name: scenario, baseURLString: "https://\(host)/mcp", authMode: .bearerToken)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ControlTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let auth = T3OAuthClient(secretStore: InMemorySecretStore(), session: session)
        try auth.saveBearerToken(scenario, for: server.id)
        let client = T3MCPClient(instance: server, oauthClient: auth, session: session)
        let outcome = try await client.controlRun(threadId: "t", projectId: "p", runId: "r",
                                                  action: action, clientRequestId: "key")
        XCTAssertEqual(outcome, expected, scenario)
        let calls = ControlTransport.takeCalls(host)
        var args = ["threadId": "t", "runId": "r", "clientRequestId": "key"]
        let tool: String
        switch action {
        case .interrupt: tool = "t3_thread_interrupt"
        case .steer:
            tool = "t3_thread_send"
            args["mode"] = "steer"
            args["message"] = "redirect"
        }
        let mutations = calls.filter { $0.0 != "tools/list" }
        XCTAssertEqual(mutations.count, writes, scenario)
        if writes == 1 {
            XCTAssertEqual(calls.map(\.0), ["tools/list", tool])
            XCTAssertEqual(mutations.first?.1, args)
        }
    }
}

private final class ControlTransport: URLProtocol {
    typealias Call = (String, [String: String])
    private static let calls = OSAllocatedUnfairLock<[String: [Call]]>(initialState: [:])
    private static let clientInfos = OSAllocatedUnfairLock<[String: [String: String]]>(initialState: [:])

    static func takeCalls(_ host: String) -> [Call] {
        calls.withLock { $0.removeValue(forKey: host) ?? [] }
    }

    static func takeClientInfo(_ host: String) -> [String: String]? {
        clientInfos.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let raw: Any
            if let data = request.httpBody {
                raw = try JSONSerialization.jsonObject(with: data)
            } else {
                let stream = try XCTUnwrap(request.httpBodyStream)
                stream.open()
                defer { stream.close() }
                raw = try JSONSerialization.jsonObject(with: stream)
            }
            let body = try XCTUnwrap(raw as? [String: Any])
            let url = try XCTUnwrap(request.url)
            let scenario = String(try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization")).dropFirst(7))
            let params = body["params"] as? [String: Any]
            let name = params?["name"] as? String ?? body["method"] as? String ?? ""
            let args = params?["arguments"] as? [String: String] ?? [:]
            if name == "initialize", let info = params?["clientInfo"] as? [String: String] {
                Self.clientInfos.withLock { $0[url.host!] = info }
            }
            if name != "initialize" && name != "notifications/initialized" {
                Self.calls.withLock { $0[url.host!, default: []].append((name, args)) }
            }
            var result: [String: Any] = [:]
            var code = 200
            switch name {
            case "initialize", "notifications/initialized": break
            case "tools/list":
                var fields = ["threadId", "clientRequestId", "mode", "message"]
                if scenario != "no-run-target" { fields.append("runId") }
                let properties = Dictionary(uniqueKeysWithValues: fields.map { ($0, ["type": "string"]) })
                let schema: [String: Any] = ["type": "object", "properties": properties, "additionalProperties": true]
                result["tools"] = ["t3_thread_interrupt", "t3_thread_send"].map { ["name": $0, "inputSchema": schema] }
            case "t3_thread_interrupt", "t3_thread_send":
                if scenario == "timeout" { throw URLError(.timedOut) }
                if scenario == "expired-session" { code = 404 }
                if scenario == "error-stale" {
                    result = ["isError": true, "content": [["type": "text", "text": "Run is not active"]]]
                } else if scenario == "error-read-only" {
                    result = ["isError": true, "content": [["type": "text", "text": "Thread is read-only"]]]
                } else if scenario == "error-archived" {
                    result = ["isError": true, "content": [["type": "text", "text": "Thread is archived"]]]
                } else {
                    var receipt = ["threadId": "t", "runId": "r", "status": scenario, "delivery": scenario]
                    if scenario == "wrong-receipt" {
                        receipt = ["threadId": "t", "runId": "replacement", "status": "interrupted", "delivery": "steered"]
                    }
                    result = ["structuredContent": receipt, "isError": scenario == "denied"]
                }
            default: XCTFail("Unexpected request \(name)")
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": body["id"] ?? 0, "result": result
            ])
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "test"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
