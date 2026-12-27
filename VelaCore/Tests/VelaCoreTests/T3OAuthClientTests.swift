import Foundation
import os
import XCTest
@testable import VelaCore

final class T3OAuthClientTests: XCTestCase {
    private func makeSession() -> (String, URLSession) {
        let host = "oauth-\(UUID().uuidString.lowercased()).invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OAuthStubProtocol.self]
        return (host, URLSession(configuration: config))
    }

    func testFormEncodingEscapesReservedCharactersInTokenExchange() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }

        let server = T3InstanceConfig(
            name: "OAuth Test",
            baseURLString: "https://\(host)/mcp?a=1&b=2+3",
            authMode: .oauth
        )
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)

        let pending = try await auth.beginAuthorization(
            for: server,
            redirectURI: "http://127.0.0.1:54321/callback"
        )

        let rawCode = "code+with&reserved=chars%20and space"
        var callbackComponents = URLComponents(string: "vela://oauth/callback")!
        callbackComponents.queryItems = [
            URLQueryItem(name: "code", value: rawCode),
            URLQueryItem(name: "state", value: pending.state)
        ]
        let callbackURL = try XCTUnwrap(callbackComponents.url)

        _ = try await auth.completeAuthorization(callbackURL: callbackURL, pending: pending, for: server)

        let body = try XCTUnwrap(OAuthStubProtocol.tokenBodies(for: host).last)
        let pairs = Dictionary(
            uniqueKeysWithValues: body.split(separator: "&").map { pair -> (String, String) in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
            }
        )

        XCTAssertEqual(pairs["grant_type"], "authorization_code")
        XCTAssertEqual(pairs["code"], "code%2Bwith%26reserved%3Dchars%2520and%20space")
        XCTAssertEqual(pairs["code"]?.removingPercentEncoding, rawCode)
        XCTAssertEqual(pairs["redirect_uri"]?.removingPercentEncoding, "http://127.0.0.1:54321/callback")
        XCTAssertEqual(pairs["resource"]?.removingPercentEncoding, "https://\(host)/mcp?a=1&b=2+3")
        XCTAssertFalse(pairs["resource"]?.contains("&") == true)
        XCTAssertFalse(pairs["resource"]?.contains("+") == true)
        XCTAssertFalse(pairs["resource"]?.contains("=") == true)
    }

    func testFormEncodingEscapesReservedCharactersInTokenRefresh() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }

        let server = T3InstanceConfig(
            name: "Refresh Test",
            baseURLString: "https://\(host)/mcp?env=prod&v=1+2",
            authMode: .oauth
        )
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)

        let rawRefresh = "rt+abc&def=ghi%25jkl mno"
        let expiredTokens = OAuthTokens(
            accessToken: "stale-access",
            refreshToken: rawRefresh,
            expiresIn: 10,
            obtainedAt: Date().addingTimeInterval(-600)
        )
        let metadata = OAuthServerMetadata(
            issuer: "https://\(host)",
            authorizationEndpoint: "https://\(host)/oauth/authorize",
            tokenEndpoint: "https://\(host)/oauth/token",
            registrationEndpoint: "https://\(host)/oauth/register",
            revocationEndpoint: nil
        )
        let client = OAuthClientRegistration(
            clientId: "client+1&2=3",
            clientSecret: nil,
            redirectUris: ["http://127.0.0.1:50000/callback"]
        )
        try auth.saveState(
            PersistedOAuthState(metadata: metadata, client: client, tokens: expiredTokens),
            for: server.id
        )

        let refreshedAccess = try await auth.validAccessToken(for: server)
        XCTAssertEqual(refreshedAccess, "fresh-access-token")

        let body = try XCTUnwrap(OAuthStubProtocol.tokenBodies(for: host).last)
        let pairs = Dictionary(
            uniqueKeysWithValues: body.split(separator: "&").map { pair -> (String, String) in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
            }
        )

        XCTAssertEqual(pairs["grant_type"], "refresh_token")
        XCTAssertEqual(pairs["refresh_token"], "rt%2Babc%26def%3Dghi%2525jkl%20mno")
        XCTAssertEqual(pairs["refresh_token"]?.removingPercentEncoding, rawRefresh)
        XCTAssertEqual(pairs["client_id"], "client%2B1%262%3D3")
        XCTAssertEqual(pairs["resource"]?.removingPercentEncoding, "https://\(host)/mcp?env=prod&v=1+2")
    }

    func testLoopbackClientRegistrationReusedAcrossEphemeralPorts() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }

        let server = T3InstanceConfig(
            name: "Loopback Reuse",
            baseURLString: "https://\(host)/mcp",
            authMode: .oauth
        )
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)

        let first = try await auth.beginAuthorization(
            for: server,
            redirectURI: "http://127.0.0.1:51001/callback"
        )
        XCTAssertEqual(OAuthStubProtocol.registrationCount(for: host), 1)

        // Different ephemeral port on 127.0.0.1 with the same path reuses the registered client.
        let second = try await auth.beginAuthorization(
            for: server,
            redirectURI: "http://127.0.0.1:59999/callback"
        )
        XCTAssertEqual(OAuthStubProtocol.registrationCount(for: host), 1)
        XCTAssertEqual(second.client.clientId, first.client.clientId)
        let secondItems = URLComponents(url: second.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(
            secondItems.first(where: { $0.name == "redirect_uri" })?.value,
            "http://127.0.0.1:59999/callback"
        )

        // A different loopback path triggers a fresh registration.
        let third = try await auth.beginAuthorization(
            for: server,
            redirectURI: "http://127.0.0.1:60000/other"
        )
        XCTAssertEqual(OAuthStubProtocol.registrationCount(for: host), 2)
        XCTAssertNotEqual(third.client.clientId, first.client.clientId)
    }

    func testRedirectURIMatchingRules() {
        XCTAssertTrue(T3OAuthClient.redirectURI("http://127.0.0.1:50001/callback", matches: "http://127.0.0.1:50002/callback"))
        XCTAssertTrue(T3OAuthClient.redirectURI("http://127.0.0.1/callback", matches: "http://127.0.0.1:50002/callback"))
        XCTAssertFalse(T3OAuthClient.redirectURI("http://127.0.0.1:50001/other", matches: "http://127.0.0.1:50002/callback"))
        XCTAssertFalse(T3OAuthClient.redirectURI("https://127.0.0.1:50001/callback", matches: "http://127.0.0.1:50002/callback"))
        XCTAssertFalse(T3OAuthClient.redirectURI("http://example.com:50001/callback", matches: "http://example.com:50002/callback"))
        XCTAssertTrue(T3OAuthClient.redirectURI("vela://oauth/callback", matches: "vela://oauth/callback"))
        XCTAssertFalse(T3OAuthClient.redirectURI("vela://oauth/other", matches: "vela://oauth/callback"))
    }

    func testConcurrentRefreshSendsSingleTokenRequest() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }
        OAuthStubProtocol.setTokenDelay(0.05, for: host)

        let server = T3InstanceConfig(name: "Concurrent Refresh", baseURLString: "https://\(host)/mcp", authMode: .oauth)
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)
        try seedOAuthState(
            auth: auth,
            server: server,
            host: host,
            tokens: OAuthTokens(
                accessToken: "expired-token",
                refreshToken: "single-use-rt",
                expiresIn: 10,
                obtainedAt: Date().addingTimeInterval(-600)
            )
        )

        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await auth.validAccessToken(for: server)
                }
            }
            var collected: [String] = []
            for try await token in group { collected.append(token) }
            return collected
        }

        XCTAssertEqual(results.count, 8)
        XCTAssertTrue(results.allSatisfy { $0 == "fresh-access-token" })
        XCTAssertEqual(OAuthStubProtocol.tokenBodies(for: host).count, 1)
    }

    func testExpiredTokenWithoutRefreshTokenMovesServerToSignedOut() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }

        let server = T3InstanceConfig(name: "No RT", baseURLString: "https://\(host)/mcp", authMode: .oauth)
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)
        try seedOAuthState(
            auth: auth,
            server: server,
            host: host,
            tokens: OAuthTokens(
                accessToken: "expired-no-rt",
                refreshToken: nil,
                expiresIn: 10,
                obtainedAt: Date().addingTimeInterval(-600)
            )
        )

        do {
            _ = try await auth.validAccessToken(for: server)
            XCTFail("Expected sessionExpired")
        } catch T3OAuthError.sessionExpired {}

        XCTAssertFalse(auth.isAuthorized(instance: server))
        XCTAssertTrue(auth.isSignedOut(for: server.id))
        XCTAssertNil(auth.loadState(for: server.id)?.tokens)
        XCTAssertEqual(auth.loadState(for: server.id)?.client?.clientId, "client-seed")
    }

    func testInvalidGrantClearsTokensPreservesRegistrationAndMarksSignedOut() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }
        OAuthStubProtocol.setTokenResponse(status: 400, json: ["error": "invalid_grant"], for: host)

        let server = T3InstanceConfig(name: "Revoked", baseURLString: "https://\(host)/mcp", authMode: .oauth)
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)
        try seedOAuthState(
            auth: auth,
            server: server,
            host: host,
            tokens: OAuthTokens(
                accessToken: "expired-token",
                refreshToken: "revoked-rt",
                expiresIn: 10,
                obtainedAt: Date().addingTimeInterval(-600)
            )
        )

        do {
            _ = try await auth.validAccessToken(for: server)
            XCTFail("Expected sessionExpired")
        } catch T3OAuthError.sessionExpired {}

        XCTAssertFalse(auth.isAuthorized(instance: server))
        XCTAssertTrue(auth.isSignedOut(for: server.id))
        XCTAssertNil(auth.loadState(for: server.id)?.tokens)
        XCTAssertEqual(auth.loadState(for: server.id)?.client?.clientId, "client-seed")
    }

    func testMCP401TriggersSingleRefreshAndRetry() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }
        OAuthStubProtocol.setAcceptedMCPToken("fresh-access-token", for: host)

        let server = T3InstanceConfig(name: "Retry 401", baseURLString: "https://\(host)/mcp", authMode: .oauth)
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)
        // Token without expiresIn is never proactively refreshed — only 401 can trigger refresh.
        try seedOAuthState(
            auth: auth,
            server: server,
            host: host,
            tokens: OAuthTokens(
                accessToken: "revoked-early-token",
                refreshToken: "valid-rt",
                expiresIn: nil
            )
        )

        let client = T3MCPClient(instance: server, oauthClient: auth, session: session)
        let projects = try await client.listProjects(limit: 10)
        XCTAssertEqual(projects.map(\.title), ["Assistant"])
        XCTAssertEqual(OAuthStubProtocol.tokenBodies(for: host).count, 1)
    }

    func testMCP401AfterRefreshMarksServerSignedOut() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }
        // Server rejects both the initial token and the freshly minted token.
        OAuthStubProtocol.setAcceptedMCPToken("some-other-token", for: host)

        let server = T3InstanceConfig(name: "Still 401", baseURLString: "https://\(host)/mcp", authMode: .oauth)
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)
        try seedOAuthState(
            auth: auth,
            server: server,
            host: host,
            tokens: OAuthTokens(accessToken: "stale-token", refreshToken: "valid-rt", expiresIn: nil)
        )

        let client = T3MCPClient(instance: server, oauthClient: auth, session: session)
        do {
            _ = try await client.listProjects(limit: 10)
            XCTFail("Expected sessionExpired")
        } catch T3OAuthError.sessionExpired {}

        XCTAssertEqual(OAuthStubProtocol.tokenBodies(for: host).count, 1)
        XCTAssertFalse(auth.isAuthorized(instance: server))
        XCTAssertTrue(auth.isSignedOut(for: server.id))
        XCTAssertEqual(auth.loadState(for: server.id)?.client?.clientId, "client-seed")
    }

    func testMCP401NeverReplaysNonIdempotentToolCalls() async throws {
        let (host, session) = makeSession()
        defer {
            session.invalidateAndCancel()
            OAuthStubProtocol.clear(host: host)
        }
        // Allow initialize to succeed with "initial-token", then reject tool call with 401.
        OAuthStubProtocol.setAcceptedMCPToken("initial-token", for: host)

        let server = T3InstanceConfig(name: "NonIdempotent", baseURLString: "https://\(host)/mcp", authMode: .oauth)
        let store = InMemorySecretStore()
        let auth = T3OAuthClient(secretStore: store, session: session)
        try seedOAuthState(
            auth: auth,
            server: server,
            host: host,
            tokens: OAuthTokens(accessToken: "initial-token", refreshToken: "valid-rt", expiresIn: nil)
        )

        let client = T3MCPClient(instance: server, oauthClient: auth, session: session)
        try await client.ensureInitialized()

        // Rotate required token on the server so the next tool call gets 401.
        OAuthStubProtocol.setAcceptedMCPToken("fresh-access-token", for: host)

        do {
            _ = try await client.runScheduledTaskNow(scheduledTaskId: "task-1")
            XCTFail("Expected unauthorized without replay")
        } catch T3MCPError.unauthorized {}

        XCTAssertEqual(OAuthStubProtocol.tokenBodies(for: host).count, 0)
        XCTAssertEqual(OAuthStubProtocol.mcpToolCallCount(for: host, tool: "run_scheduled_task_now"), 1)
    }

    func testOAuthMetadataValidationRejectsMismatchedIssuerAndCrossOriginHTTPEndpoints() throws {
        let serverBase = try XCTUnwrap(URL(string: "https://t3.example.ts.net:8443"))

        let valid = OAuthServerMetadata(
            issuer: "https://t3.example.ts.net:8443",
            authorizationEndpoint: "https://t3.example.ts.net:8443/oauth/authorize",
            tokenEndpoint: "https://auth.example.com/oauth/token",
            registrationEndpoint: "https://t3.example.ts.net:8443/oauth/register",
            revocationEndpoint: nil
        )
        XCTAssertNoThrow(try T3OAuthClient.validateMetadata(valid, for: serverBase))

        // Same-origin HTTP server (e.g. LAN/tailnet) is allowed when endpoints share its origin.
        let localBase = try XCTUnwrap(URL(string: "http://workstation:3773"))
        let validLocal = OAuthServerMetadata(
            issuer: "http://workstation:3773",
            authorizationEndpoint: "http://workstation:3773/oauth/authorize",
            tokenEndpoint: "http://workstation:3773/oauth/token",
            registrationEndpoint: "http://workstation:3773/oauth/register",
            revocationEndpoint: nil
        )
        XCTAssertNoThrow(try T3OAuthClient.validateMetadata(validLocal, for: localBase))

        // Mismatched issuer fails discovery.
        let badIssuer = OAuthServerMetadata(
            issuer: "https://evil.example.com",
            authorizationEndpoint: "https://t3.example.ts.net:8443/oauth/authorize",
            tokenEndpoint: "https://t3.example.ts.net:8443/oauth/token",
            registrationEndpoint: nil,
            revocationEndpoint: nil
        )
        XCTAssertThrowsError(try T3OAuthClient.validateMetadata(badIssuer, for: serverBase)) { error in
            guard case T3OAuthError.discoveryFailed = error else {
                return XCTFail("Expected discoveryFailed, got \(error)")
            }
        }

        // Cross-origin HTTP token_endpoint fails discovery.
        let badTokenEndpoint = OAuthServerMetadata(
            issuer: "https://t3.example.ts.net:8443",
            authorizationEndpoint: "https://t3.example.ts.net:8443/oauth/authorize",
            tokenEndpoint: "http://attacker.example.com/oauth/token",
            registrationEndpoint: nil,
            revocationEndpoint: nil
        )
        XCTAssertThrowsError(try T3OAuthClient.validateMetadata(badTokenEndpoint, for: serverBase)) { error in
            guard case T3OAuthError.discoveryFailed = error else {
                return XCTFail("Expected discoveryFailed, got \(error)")
            }
        }
    }

    private func seedOAuthState(
        auth: T3OAuthClient,
        server: T3InstanceConfig,
        host: String,
        tokens: OAuthTokens
    ) throws {
        let metadata = OAuthServerMetadata(
            issuer: "https://\(host)",
            authorizationEndpoint: "https://\(host)/oauth/authorize",
            tokenEndpoint: "https://\(host)/oauth/token",
            registrationEndpoint: "https://\(host)/oauth/register",
            revocationEndpoint: nil
        )
        let client = OAuthClientRegistration(
            clientId: "client-seed",
            clientSecret: nil,
            redirectUris: ["http://127.0.0.1:50000/callback"]
        )
        try auth.saveState(
            PersistedOAuthState(metadata: metadata, client: client, tokens: tokens),
            for: server.id
        )
    }
}

private final class OAuthStubProtocol: URLProtocol {
    private struct StubState: Sendable {
        var registrationsByHost: [String: Int] = [:]
        var tokenBodiesByHost: [String: [String]] = [:]
        var tokenDelayByHost: [String: TimeInterval] = [:]
        var customTokenResponseByHost: [String: (status: Int, data: Data)] = [:]
        var acceptedMCPTokenByHost: [String: String] = [:]
        var mcpToolCallsByHost: [String: [String: Int]] = [:]
    }

    private static let state = OSAllocatedUnfairLock<StubState>(initialState: StubState())

    static func registrationCount(for host: String) -> Int {
        state.withLock { $0.registrationsByHost[host, default: 0] }
    }

    static func tokenBodies(for host: String) -> [String] {
        state.withLock { $0.tokenBodiesByHost[host, default: []] }
    }

    static func setTokenDelay(_ delay: TimeInterval, for host: String) {
        state.withLock { $0.tokenDelayByHost[host] = delay }
    }

    static func setTokenResponse(status: Int, json: [String: Any], for host: String) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        state.withLock { $0.customTokenResponseByHost[host] = (status, data) }
    }

    static func setAcceptedMCPToken(_ token: String, for host: String) {
        state.withLock { $0.acceptedMCPTokenByHost[host] = token }
    }

    static func mcpToolCallCount(for host: String, tool: String) -> Int {
        state.withLock { $0.mcpToolCallsByHost[host]?[tool] ?? 0 }
    }

    static func clear(host: String) {
        state.withLock { s in
            s.registrationsByHost[host] = nil
            s.tokenBodiesByHost[host] = nil
            s.tokenDelayByHost[host] = nil
            s.customTokenResponseByHost[host] = nil
            s.acceptedMCPTokenByHost[host] = nil
            s.mcpToolCallsByHost[host] = nil
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasPrefix("oauth-") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let bodyData: Data = {
            if let direct = request.httpBody { return direct }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var out = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                out.append(buffer, count: count)
            }
            return out
        }()

        let responseJSON: [String: Any]
        switch url.path {
        case "/.well-known/oauth-authorization-server":
            responseJSON = [
                "issuer": "https://\(host)",
                "authorization_endpoint": "https://\(host)/oauth/authorize",
                "token_endpoint": "https://\(host)/oauth/token",
                "registration_endpoint": "https://\(host)/oauth/register"
            ]
        case "/oauth/register":
            let count: Int = Self.state.withLock { s in
                let next = s.registrationsByHost[host, default: 0] + 1
                s.registrationsByHost[host] = next
                return next
            }
            let payload = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let redirectUris = (payload["redirect_uris"] as? [String]) ?? []
            responseJSON = [
                "client_id": "client-\(count)",
                "redirect_uris": redirectUris
            ]
        case "/oauth/token":
            let delay = Self.state.withLock { $0.tokenDelayByHost[host] ?? 0 }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            let bodyText = String(data: bodyData, encoding: .utf8) ?? ""
            let custom = Self.state.withLock { s -> (status: Int, data: Data)? in
                s.tokenBodiesByHost[host, default: []].append(bodyText)
                return s.customTokenResponseByHost[host]
            }
            if let custom {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: custom.status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: custom.data)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            responseJSON = [
                "access_token": "fresh-access-token",
                "token_type": "Bearer",
                "refresh_token": "next-refresh-token",
                "expires_in": 3600
            ]
        case "/mcp":
            let expectedToken = Self.state.withLock { $0.acceptedMCPTokenByHost[host] }
            let rpc = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let method = rpc["method"] as? String ?? ""
            if method == "tools/call",
               let params = rpc["params"] as? [String: Any],
               let toolName = params["name"] as? String {
                Self.state.withLock { s in
                    s.mcpToolCallsByHost[host, default: [:]][toolName, default: 0] += 1
                }
            }
            if let expectedToken, request.value(forHTTPHeaderField: "Authorization") != "Bearer \(expectedToken)" {
                let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data())
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let rpcID = rpc["id"] as? Int
            if method == "notifications/initialized" {
                let response = HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: ["Mcp-Session-Id": "sess-1"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data())
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let result: Any
            if method == "initialize" {
                result = ["protocolVersion": "2025-03-26", "capabilities": [:]]
            } else {
                result = ["structuredContent": ["projects": [["id": "proj-1", "title": "Assistant"]]]]
            }
            var envelope: [String: Any] = ["jsonrpc": "2.0", "result": result]
            if let rpcID { envelope["id"] = rpcID }
            let data = (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "sess-1"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        default:
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let data = (try? JSONSerialization.data(withJSONObject: responseJSON)) ?? Data()
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
