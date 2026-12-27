import CryptoKit
import Foundation
import os

public struct OAuthServerMetadata: Codable, Sendable {
    public let issuer: String?
    public let authorizationEndpoint: String
    public let tokenEndpoint: String
    public let registrationEndpoint: String?
    public let revocationEndpoint: String?

    public init(
        issuer: String? = nil,
        authorizationEndpoint: String,
        tokenEndpoint: String,
        registrationEndpoint: String? = nil,
        revocationEndpoint: String? = nil
    ) {
        self.issuer = issuer
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.registrationEndpoint = registrationEndpoint
        self.revocationEndpoint = revocationEndpoint
    }

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case revocationEndpoint = "revocation_endpoint"
    }
}

public struct OAuthClientRegistration: Codable, Sendable {
    public let clientId: String
    public let clientSecret: String?
    public let redirectUris: [String]?

    public init(
        clientId: String,
        clientSecret: String? = nil,
        redirectUris: [String]? = nil
    ) {
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.redirectUris = redirectUris
    }

    enum CodingKeys: String, CodingKey {
        case clientId = "client_id"
        case clientSecret = "client_secret"
        case redirectUris = "redirect_uris"
    }
}

public struct OAuthTokens: Codable, Sendable, Equatable {
    public let accessToken: String
    public let tokenType: String?
    public let refreshToken: String?
    public let expiresIn: Int?
    public let scope: String?
    public let obtainedAt: Date

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case scope
        case obtainedAt
    }

    public init(
        accessToken: String,
        tokenType: String? = "Bearer",
        refreshToken: String? = nil,
        expiresIn: Int? = nil,
        scope: String? = nil,
        obtainedAt: Date = Date()
    ) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.refreshToken = refreshToken
        self.expiresIn = expiresIn
        self.scope = scope
        self.obtainedAt = obtainedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decode(String.self, forKey: .accessToken)
        tokenType = try container.decodeIfPresent(String.self, forKey: .tokenType)
        refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
        expiresIn = try container.decodeIfPresent(Int.self, forKey: .expiresIn)
        scope = try container.decodeIfPresent(String.self, forKey: .scope)
        obtainedAt = try container.decodeIfPresent(Date.self, forKey: .obtainedAt) ?? Date()
    }

    public var isLikelyExpired: Bool {
        guard let expiresIn else { return false }
        // Refresh 60 seconds early
        return Date().timeIntervalSince(obtainedAt) >= Double(max(0, expiresIn - 60))
    }
}

public struct PersistedOAuthState: Codable, Sendable {
    public var metadata: OAuthServerMetadata?
    public var client: OAuthClientRegistration?
    public var tokens: OAuthTokens?

    public init(
        metadata: OAuthServerMetadata? = nil,
        client: OAuthClientRegistration? = nil,
        tokens: OAuthTokens? = nil
    ) {
        self.metadata = metadata
        self.client = client
        self.tokens = tokens
    }
}

public struct PendingOAuthAuthorization: Sendable {
    fileprivate let generation: UInt64
    public let authorizationURL: URL
    public let state: String
    public let codeVerifier: String
    public let redirectURI: String
    public let metadata: OAuthServerMetadata
    public let client: OAuthClientRegistration
}

public enum T3OAuthError: Error, LocalizedError {
    case invalidServerURL
    case discoveryFailed(String)
    case registrationFailed(String)
    case missingAuthorizationCode
    case stateMismatch
    case tokenExchangeFailed(String)
    case sessionExpired
    case notAuthorized

    public var errorDescription: String? {
        localizedDescription(for: CoreL10n.preferredLanguage)
    }

    public func localizedDescription(for language: VoiceLanguage) -> String {
        switch self {
        case .invalidServerURL:
            return CoreL10n.string("Invalid T3 Code server URL.", language: language)
        case .discoveryFailed(let msg):
            return CoreL10n.string("OAuth discovery failed: \(msg)", language: language)
        case .registrationFailed(let msg):
            return CoreL10n.string("OAuth client registration failed: \(msg)", language: language)
        case .missingAuthorizationCode:
            return CoreL10n.string("Authorization callback did not include a code.", language: language)
        case .stateMismatch:
            return CoreL10n.string("OAuth state mismatch.", language: language)
        case .tokenExchangeFailed(let msg):
            return CoreL10n.string("OAuth token exchange failed: \(msg)", language: language)
        case .sessionExpired:
            return CoreL10n.string("Your session expired. Reconnect this server in Settings.", language: language)
        case .notAuthorized:
            return CoreL10n.string("Instance is not authorized yet. Connect it in Settings.", language: language)
        }
    }
}

public enum PKCEHelper {
    public static func generateCodeVerifier(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    public static func codeChallengeS256(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public final class T3OAuthClient: Sendable {
    public static let defaultCallbackScheme = "vela"
    public static let defaultRedirectURI = "vela://oauth/callback"
    public static let defaultScope = "orchestration:read orchestration:operate"

    private struct LockState: Sendable {
        var generations: [UUID: UInt64] = [:]
        var inFlightRefreshes: [UUID: (id: UUID, task: Task<String, Error>)] = [:]
        var signedOutInstances: Set<UUID> = []
        var authStateChangedHandler: (@Sendable (UUID) -> Void)?
    }

    private let secretStore: SecretStoreProtocol
    private let session: URLSession
    private let stateLock = OSAllocatedUnfairLock<LockState>(initialState: LockState())

    public var onAuthStateChanged: (@Sendable (UUID) -> Void)? {
        get { stateLock.withLock { $0.authStateChangedHandler } }
        set { stateLock.withLock { $0.authStateChangedHandler = newValue } }
    }

    func credentialGeneration(for id: UUID) -> UInt64 {
        stateLock.withLock { $0.generations[id, default: 0] }
    }

    public func isSignedOut(for instanceId: UUID) -> Bool {
        stateLock.withLock { $0.signedOutInstances.contains(instanceId) }
    }

    private func persist(_ state: PersistedOAuthState, for id: UUID, generation: UInt64) throws {
        try stateLock.withLock { s in
            guard s.generations[id, default: 0] == generation else { throw CancellationError() }
            try secretStore.saveCodable(state, forKey: stateKey(for: id))
        }
    }

    public init(secretStore: SecretStoreProtocol, session: URLSession = .shared) {
        self.secretStore = secretStore
        self.session = session
    }

    private func stateKey(for instanceId: UUID) -> String {
        "t3_oauth_state_\(instanceId.uuidString)"
    }

    private func bearerKey(for instanceId: UUID) -> String {
        "t3_bearer_\(instanceId.uuidString)"
    }

    public func loadState(for instanceId: UUID) -> PersistedOAuthState? {
        try? secretStore.loadCodable(PersistedOAuthState.self, forKey: stateKey(for: instanceId))
    }

    public func saveState(_ state: PersistedOAuthState, for instanceId: UUID) throws {
        let handler: (@Sendable (UUID) -> Void)? = try stateLock.withLock { s in
            try secretStore.saveCodable(state, forKey: stateKey(for: instanceId))
            s.generations[instanceId, default: 0] &+= 1
            if state.tokens?.accessToken.isEmpty == false {
                s.signedOutInstances.remove(instanceId)
            }
            return s.authStateChangedHandler
        }
        handler?(instanceId)
    }

    /// Serialize the wipe with token refreshes and pending OAuth callbacks.
    public func resetCredentials(for servers: [UUID]) throws {
        try stateLock.withLock { s in
            for id in servers {
                s.generations[id, default: 0] &+= 1
                s.inFlightRefreshes.removeValue(forKey: id)?.task.cancel()
                s.signedOutInstances.remove(id)
            }
            for (_, entry) in s.inFlightRefreshes { entry.task.cancel() }
            s.inFlightRefreshes.removeAll()
            s.signedOutInstances.removeAll()
            try secretStore.deleteAll()
        }
    }

    public func clearAuth(for instanceId: UUID) {
        let handler: (@Sendable (UUID) -> Void)? = stateLock.withLock { s in
            s.generations[instanceId, default: 0] &+= 1
            s.inFlightRefreshes.removeValue(forKey: instanceId)?.task.cancel()
            s.signedOutInstances.remove(instanceId)
            do {
                try secretStore.delete(forKey: stateKey(for: instanceId))
            } catch {
                let ns = error as NSError
                Log.storage.error("Failed to delete OAuth state domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
            do {
                try secretStore.delete(forKey: bearerKey(for: instanceId))
            } catch {
                let ns = error as NSError
                Log.storage.error("Failed to delete bearer token domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
            return s.authStateChangedHandler
        }
        handler?(instanceId)
    }

    /// Clears saved OAuth tokens while preserving client registration and metadata,
    /// moving the server into a signed-out state that prompts the user to reconnect.
    public func markSignedOut(for instanceId: UUID, expectedGeneration: UInt64? = nil) {
        let handler: (@Sendable (UUID) -> Void)? = stateLock.withLock { s in
            if let expectedGeneration, s.generations[instanceId, default: 0] != expectedGeneration {
                return nil
            }
            s.generations[instanceId, default: 0] &+= 1
            s.inFlightRefreshes.removeValue(forKey: instanceId)?.task.cancel()
            s.signedOutInstances.insert(instanceId)
            do {
                if var state = try secretStore.loadCodable(PersistedOAuthState.self, forKey: stateKey(for: instanceId)) {
                    state.tokens = nil
                    try secretStore.saveCodable(state, forKey: stateKey(for: instanceId))
                }
            } catch {
                let ns = error as NSError
                Log.storage.error("Failed to persist signed-out OAuth state domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
            Log.oauth.warning("Marked OAuth server signed out")
            return s.authStateChangedHandler
        }
        handler?(instanceId)
    }

    public func saveBearerToken(_ token: String, for instanceId: UUID) throws {
        let handler: (@Sendable (UUID) -> Void)? = try stateLock.withLock { s in
            let replaced = loadBearerToken(for: instanceId) != token
            try secretStore.saveString(token, forKey: bearerKey(for: instanceId))
            s.signedOutInstances.remove(instanceId)
            if replaced { s.generations[instanceId, default: 0] &+= 1 }
            return s.authStateChangedHandler
        }
        handler?(instanceId)
    }

    public func loadBearerToken(for instanceId: UUID) -> String? {
        try? secretStore.loadString(forKey: bearerKey(for: instanceId))
    }

    public func isAuthorized(instance: T3InstanceConfig) -> Bool {
        switch instance.authMode {
        case .bearerToken:
            return !(loadBearerToken(for: instance.id)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        case .oauth:
            return loadState(for: instance.id)?.tokens?.accessToken.isEmpty == false
        }
    }

    /// Discovers OAuth metadata, registers the mobile client if needed, and builds the browser auth URL.
    public func beginAuthorization(
        for instance: T3InstanceConfig,
        redirectURI: String = T3OAuthClient.defaultRedirectURI
    ) async throws -> PendingOAuthAuthorization {
        guard let serverBaseURL = instance.serverBaseURL else {
            throw T3OAuthError.invalidServerURL
        }

        let generation = credentialGeneration(for: instance.id)
        let metadata = try await discoverMetadata(serverBaseURL: serverBaseURL)
        var persisted = loadState(for: instance.id) ?? PersistedOAuthState()
        persisted.metadata = metadata

        let client: OAuthClientRegistration
        if let existing = persisted.client,
           existing.redirectUris?.contains(where: { Self.redirectURI(redirectURI, matches: $0) }) == true {
            client = existing
        } else {
            client = try await registerClient(metadata: metadata, redirectURI: redirectURI)
            persisted.client = client
        }
        try persist(persisted, for: instance.id, generation: generation)

        let codeVerifier = PKCEHelper.generateCodeVerifier()
        let codeChallenge = PKCEHelper.codeChallengeS256(for: codeVerifier)
        let state = PKCEHelper.generateCodeVerifier(byteCount: 24)

        guard var components = URLComponents(string: metadata.authorizationEndpoint) else {
            throw T3OAuthError.discoveryFailed("Invalid authorization_endpoint")
        }
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: client.clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: Self.defaultScope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        if let mcpURL = instance.mcpURL {
            components.queryItems?.append(URLQueryItem(name: "resource", value: mcpURL.absoluteString))
        }

        guard let authURL = components.url else {
            throw T3OAuthError.discoveryFailed("Could not construct authorization URL")
        }

        return PendingOAuthAuthorization(
            generation: generation,
            authorizationURL: authURL,
            state: state,
            codeVerifier: codeVerifier,
            redirectURI: redirectURI,
            metadata: metadata,
            client: client
        )
    }

    /// Exchanges the callback URL's authorization code for access/refresh tokens and saves them in Keychain.
    public func completeAuthorization(
        callbackURL: URL,
        pending: PendingOAuthAuthorization,
        for instance: T3InstanceConfig
    ) async throws -> OAuthTokens {
        guard credentialGeneration(for: instance.id) == pending.generation else { throw CancellationError() }
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw T3OAuthError.missingAuthorizationCode
        }
        let items = Dictionary(
            (components.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let value = item.value else { return nil }
                return (item.name, value)
            },
            uniquingKeysWith: { _, latest in latest }
        )

        if let error = items["error"] {
            let desc = items["error_description"] ?? error
            throw T3OAuthError.tokenExchangeFailed(desc)
        }
        guard let code = items["code"], !code.isEmpty else {
            throw T3OAuthError.missingAuthorizationCode
        }
        guard items["state"] == pending.state else {
            throw T3OAuthError.stateMismatch
        }

        guard let tokenURL = URL(string: pending.metadata.tokenEndpoint) else {
            throw T3OAuthError.tokenExchangeFailed("Invalid token_endpoint")
        }

        var params: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", pending.redirectURI),
            ("client_id", pending.client.clientId),
            ("code_verifier", pending.codeVerifier)
        ]
        if let mcpURL = instance.mcpURL {
            params.append(("resource", mcpURL.absoluteString))
        }

        let tokens = try await postTokenRequest(url: tokenURL, formParameters: params)
        var state = loadState(for: instance.id) ?? PersistedOAuthState()
        state.metadata = pending.metadata
        state.client = pending.client
        state.tokens = tokens
        let finalState = state
        let handler: (@Sendable (UUID) -> Void)? = try stateLock.withLock { s in
            guard s.generations[instance.id, default: 0] == pending.generation else { throw CancellationError() }
            try secretStore.saveCodable(finalState, forKey: stateKey(for: instance.id))
            s.signedOutInstances.remove(instance.id)
            s.generations[instance.id, default: 0] &+= 1
            return s.authStateChangedHandler
        }
        handler?(instance.id)
        return tokens
    }

    /// Returns a valid Bearer access token, refreshing automatically when needed.
    /// Concurrent refresh requests for the same server share a single in-flight refresh task.
    public func validAccessToken(
        for instance: T3InstanceConfig,
        forceRefresh: Bool = false,
        failingAccessToken: String? = nil
    ) async throws -> String {
        switch instance.authMode {
        case .bearerToken:
            guard let token = loadBearerToken(for: instance.id)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else {
                throw T3OAuthError.notAuthorized
            }
            return token

        case .oauth:
            let initial = stateLock.withLock { s -> (generation: UInt64, state: PersistedOAuthState?, signedOut: Bool) in
                let gen = s.generations[instance.id, default: 0]
                let state = try? secretStore.loadCodable(PersistedOAuthState.self, forKey: stateKey(for: instance.id))
                return (gen, state, s.signedOutInstances.contains(instance.id))
            }
            guard let tokens = initial.state?.tokens, !tokens.accessToken.isEmpty else {
                throw initial.signedOut ? T3OAuthError.sessionExpired : T3OAuthError.notAuthorized
            }

            if !forceRefresh && !tokens.isLikelyExpired {
                return tokens.accessToken
            }
            if forceRefresh, let failingAccessToken,
               tokens.accessToken != failingAccessToken, !tokens.isLikelyExpired {
                return tokens.accessToken
            }

            let refreshTask: Task<String, Error> = stateLock.withLock { s in
                if let existing = s.inFlightRefreshes[instance.id] {
                    return existing.task
                }
                let taskID = UUID()
                let task = Task<String, Error> { [self] in
                    defer {
                        self.stateLock.withLock { lockState in
                            if lockState.inFlightRefreshes[instance.id]?.id == taskID {
                                lockState.inFlightRefreshes[instance.id] = nil
                            }
                        }
                    }
                    return try await self.performRefresh(
                        for: instance,
                        generation: initial.generation,
                        forceRefresh: forceRefresh,
                        failingAccessToken: failingAccessToken
                    )
                }
                s.inFlightRefreshes[instance.id] = (taskID, task)
                return task
            }

            let token = try await refreshTask.value
            try Task.checkCancellation()
            // Re-read stored state in case another refresh or sign-in completed while waiting.
            if let latest = loadState(for: instance.id)?.tokens,
               !latest.accessToken.isEmpty,
               !latest.isLikelyExpired {
                return latest.accessToken
            }
            return token
        }
    }

    private func performRefresh(
        for instance: T3InstanceConfig,
        generation: UInt64,
        forceRefresh: Bool,
        failingAccessToken: String?
    ) async throws -> String {
        let snapshot = stateLock.withLock { s -> (matchesGen: Bool, state: PersistedOAuthState?, signedOut: Bool) in
            let matches = s.generations[instance.id, default: 0] == generation
            let state = try? secretStore.loadCodable(PersistedOAuthState.self, forKey: stateKey(for: instance.id))
            return (matches, state, s.signedOutInstances.contains(instance.id))
        }
        guard snapshot.matchesGen else { throw CancellationError() }
        guard let state = snapshot.state, let tokens = state.tokens, !tokens.accessToken.isEmpty else {
            throw snapshot.signedOut ? T3OAuthError.sessionExpired : T3OAuthError.notAuthorized
        }
        if !forceRefresh && !tokens.isLikelyExpired {
            return tokens.accessToken
        }
        if forceRefresh, let failingAccessToken,
           tokens.accessToken != failingAccessToken, !tokens.isLikelyExpired {
            return tokens.accessToken
        }

        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty,
              let metadata = state.metadata,
              let client = state.client,
              let tokenURL = URL(string: metadata.tokenEndpoint) else {
            markSignedOut(for: instance.id, expectedGeneration: generation)
            throw T3OAuthError.sessionExpired
        }

        var params: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", client.clientId)
        ]
        if let mcpURL = instance.mcpURL {
            params.append(("resource", mcpURL.absoluteString))
        }

        let refreshed: OAuthTokens
        do {
            refreshed = try await postTokenRequest(url: tokenURL, formParameters: params, isRefresh: true)
        } catch T3OAuthError.sessionExpired {
            markSignedOut(for: instance.id, expectedGeneration: generation)
            throw T3OAuthError.sessionExpired
        }

        let merged = OAuthTokens(
            accessToken: refreshed.accessToken,
            tokenType: refreshed.tokenType ?? tokens.tokenType,
            refreshToken: refreshed.refreshToken ?? tokens.refreshToken,
            expiresIn: refreshed.expiresIn,
            scope: refreshed.scope ?? tokens.scope,
            obtainedAt: refreshed.obtainedAt
        )

        try stateLock.withLock { s in
            guard s.generations[instance.id, default: 0] == generation else { throw CancellationError() }
            var updated = (try? secretStore.loadCodable(PersistedOAuthState.self, forKey: stateKey(for: instance.id))) ?? state
            updated.tokens = merged
            try secretStore.saveCodable(updated, forKey: stateKey(for: instance.id))
            s.signedOutInstances.remove(instance.id)
        }
        return merged.accessToken
    }

    private func discoverMetadata(serverBaseURL: URL) async throws -> OAuthServerMetadata {
        let host = serverBaseURL.host ?? "unknown"
        let wellKnownURL = serverBaseURL.appendingPathComponent(".well-known/oauth-authorization-server")
        var request = URLRequest(url: wellKnownURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            Log.oauth.error("OAuth discovery failed host=\(host, privacy: .private) status=\(status, privacy: .public)")
            throw T3OAuthError.discoveryFailed("HTTP \(status) at \(wellKnownURL.absoluteString)")
        }
        let metadata = try JSONDecoder().decode(OAuthServerMetadata.self, from: data)
        try Self.validateMetadata(metadata, for: serverBaseURL)
        Log.oauth.info("OAuth discovery succeeded host=\(host, privacy: .private)")
        return metadata
    }

    /// Ensures discovered OAuth endpoints cannot silently redirect credentials to an untrusted cleartext origin
    /// and that `issuer`, when advertised, matches the server's origin.
    public static func validateMetadata(_ metadata: OAuthServerMetadata, for serverBaseURL: URL) throws {
        if let issuer = metadata.issuer {
            guard let issuerURL = URL(string: issuer),
                  EndpointSecurity.sameOrigin(issuerURL, serverBaseURL) else {
                throw T3OAuthError.discoveryFailed("OAuth metadata issuer does not match the server origin.")
            }
        }
        let endpoints: [(String, String)] = [
            ("authorization_endpoint", metadata.authorizationEndpoint),
            ("token_endpoint", metadata.tokenEndpoint)
        ] + [
            metadata.registrationEndpoint.map { ("registration_endpoint", $0) },
            metadata.revocationEndpoint.map { ("revocation_endpoint", $0) }
        ].compactMap { $0 }

        for (name, raw) in endpoints {
            guard let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  ["https", "http"].contains(scheme),
                  let host = url.host, !host.isEmpty else {
                throw T3OAuthError.discoveryFailed("Invalid \(name) in OAuth metadata.")
            }
            guard scheme == "https" || EndpointSecurity.sameOrigin(url, serverBaseURL) else {
                throw T3OAuthError.discoveryFailed("\(name) must use HTTPS or match the server origin.")
            }
        }
    }

    private func registerClient(
        metadata: OAuthServerMetadata,
        redirectURI: String
    ) async throws -> OAuthClientRegistration {
        guard let regEndpoint = metadata.registrationEndpoint,
              let regURL = URL(string: regEndpoint) else {
            throw T3OAuthError.registrationFailed("Server does not advertise registration_endpoint")
        }

        let payload: [String: Any] = [
            "client_name": "Vela (iOS)",
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
            "scope": Self.defaultScope
        ]

        var request = URLRequest(url: regURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        let regHost = regURL.host ?? "unknown"
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            Log.oauth.error("OAuth client registration failed host=\(regHost, privacy: .private) status=\(status, privacy: .public)")
            let body = String(data: data, encoding: .utf8) ?? ""
            throw T3OAuthError.registrationFailed("HTTP \(status): \(body)")
        }
        Log.oauth.info("OAuth client registered host=\(regHost, privacy: .private)")
        return try JSONDecoder().decode(OAuthClientRegistration.self, from: data)
    }

    /// Strict RFC 3986 unreserved character set for `application/x-www-form-urlencoded` encoding,
    /// ensuring `+`, `&`, `=`, `%`, and spaces are always percent-encoded.
    private static let formURLAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func encodeFormParameters(_ formParameters: [(String, String)]) -> String {
        formParameters
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: formURLAllowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: formURLAllowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
    }

    /// Matches redirect URIs using exact equality, plus RFC 8252 §7.3 loopback port-insensitive matching
    /// for `http://127.0.0.1` redirect URIs with identical path, query, and fragment.
    static func redirectURI(_ candidate: String, matches registered: String) -> Bool {
        if candidate == registered { return true }
        guard let candidateComponents = URLComponents(string: candidate),
              let registeredComponents = URLComponents(string: registered),
              candidateComponents.scheme?.lowercased() == "http",
              registeredComponents.scheme?.lowercased() == "http",
              candidateComponents.host == "127.0.0.1",
              registeredComponents.host == "127.0.0.1",
              candidateComponents.user == nil,
              registeredComponents.user == nil,
              candidateComponents.password == nil,
              registeredComponents.password == nil,
              candidateComponents.path == registeredComponents.path,
              candidateComponents.query == registeredComponents.query,
              candidateComponents.fragment == registeredComponents.fragment else {
            return false
        }
        return true
    }

    private func postTokenRequest(
        url: URL,
        formParameters: [(String, String)],
        isRefresh: Bool = false
    ) async throws -> OAuthTokens {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let encoded = Self.encodeFormParameters(formParameters)
        request.httpBody = Data(encoded.utf8)

        let (data, response) = try await session.data(for: request)
        let host = url.host ?? "unknown"
        let grant = isRefresh ? "refresh_token" : "authorization_code"
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            Log.oauth.error("OAuth token request failed grant=\(grant, privacy: .public) host=\(host, privacy: .private) status=\(status, privacy: .public)")
            let body = String(data: data, encoding: .utf8) ?? ""
            if isRefresh && Self.isRejectedRefreshResponse(statusCode: status, data: data, body: body) {
                throw T3OAuthError.sessionExpired
            }
            throw T3OAuthError.tokenExchangeFailed("HTTP \(status): \(body)")
        }
        Log.oauth.info("OAuth token request succeeded grant=\(grant, privacy: .public) host=\(host, privacy: .private) status=\(http.statusCode, privacy: .public)")
        return try JSONDecoder().decode(OAuthTokens.self, from: data)
    }

    private static func isRejectedRefreshResponse(statusCode: Int, data: Data, body: String) -> Bool {
        if statusCode == 401 { return true }
        guard statusCode == 400 || statusCode == 403 else { return false }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = (json["error"] as? String)?.lowercased() {
            return ["invalid_grant", "invalid_token", "unauthorized_client"].contains(code)
        }
        return body.localizedCaseInsensitiveContains("invalid_grant")
    }
}
