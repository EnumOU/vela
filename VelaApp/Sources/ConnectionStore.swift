import Foundation
import Observation
import os
import VelaCore

final class MCPClientRegistry: Sendable {
    private let oauthClient: T3OAuthClient
    private let session: URLSession
    private let clientName: String
    private let clientVersion: String
    private let clients = OSAllocatedUnfairLock<[UUID: T3MCPClient]>(initialState: [:])

    static func appClientInfo(bundle: Bundle = .main) -> (name: String, version: String) {
        let rawVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (rawVersion?.isEmpty == false) ? rawVersion! : "0.1.0"
        #if os(watchOS)
        let name = "vela-watch"
        #elseif os(macOS)
        let name = "vela-macos"
        #else
        let name = "vela-ios"
        #endif
        return (name, version)
    }

    init(
        oauthClient: T3OAuthClient,
        session: URLSession,
        clientName: String = MCPClientRegistry.appClientInfo().name,
        clientVersion: String = MCPClientRegistry.appClientInfo().version
    ) {
        self.oauthClient = oauthClient
        self.session = session
        self.clientName = clientName
        self.clientVersion = clientVersion
    }

    func client(for instance: T3InstanceConfig) -> T3MCPClient {
        clients.withLock { store in
            if let existing = store[instance.id], existing.instance == instance {
                return existing
            }
            let created = T3MCPClient(
                instance: instance,
                oauthClient: oauthClient,
                session: session,
                clientName: clientName,
                clientVersion: clientVersion
            )
            store[instance.id] = created
            return created
        }
    }

    func invalidate(instanceId: UUID) {
        clients.withLock { _ = $0.removeValue(forKey: instanceId) }
    }
}

/// Manages T3 Code server configurations, authentication, MCP clients,
/// workspace resolution, capabilities, settings persistence, and setup/reset state.
@MainActor
@Observable
public final class ConnectionStore {
    static let resetKey = "vela.resetPending"
    private static let guideKey = "vela.setup.inProgress"
    private static let instancesKey = "vela.instances.v1"
    private static let activeInstanceKey = "vela.activeInstanceId.v1"
    private static let settingsKey = "vela.settings.v1"
    private static let openAIAPIKeyStoreKey = "vela.openai.apiKey"

    private static func accountIdKey(for serverId: UUID) -> String {
        "vela.accountId.\(serverId.uuidString)"
    }

    public var instances: [T3InstanceConfig] = []
    public var activeInstanceId: UUID?
    public var settings: VoiceAppSettings = VoiceAppSettings() {
        didSet {
            CoreL10n.preferredLanguage = settings.language
        }
    }
    public var assistantProjectId: String?
    public var providerCapabilities: [T3ProviderCapability] = []
    public var openAIKeySaveError: String?

    var panel: AppPanel?
    var workspaceCheck: WorkspaceCheck = .checking
    private(set) var resetIncomplete = false
    private(set) var installationID = UUID()
    private(set) var workspaceEpoch = UUID()

    private var openAIAPIKeyRevision = 0
    private var authRevision = 0

    @ObservationIgnored public let secretStore: SecretStoreProtocol
    @ObservationIgnored public let oauthClient: T3OAuthClient
    @ObservationIgnored public let oauthPresenter = OAuthSessionPresenter()
    @ObservationIgnored let session: URLSession
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let clientRegistry: MCPClientRegistry
    static let capabilitiesTTL: TimeInterval = 600
    @ObservationIgnored private var projectIdCache: [UUID: String] = [:]
    @ObservationIgnored private var capabilitiesCache: [UUID: (capabilities: [T3ProviderCapability], fetchedAt: Date)] = [:]
    @ObservationIgnored private var accountIds: [UUID: String] = [:]
    @ObservationIgnored private var pendingResetServers = Set<UUID>()
    @ObservationIgnored var now: () -> Date = Date.init

    @ObservationIgnored var onServerCleared: ((UUID) -> Void)?
    @ObservationIgnored var onServerActivated: ((T3InstanceConfig?, Bool) -> Void)?
    @ObservationIgnored var onSettingsSaved: ((Bool) -> Void)?
    @ObservationIgnored var onActiveInstanceSignedOut: (() -> Void)?

    public init(
        secretStore: SecretStoreProtocol = KeychainStore(),
        session: URLSession = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.secretStore = secretStore
        self.session = session
        self.defaults = defaults
        self.oauthClient = T3OAuthClient(secretStore: secretStore, session: session)
        self.clientRegistry = MCPClientRegistry(oauthClient: self.oauthClient, session: session)

        self.oauthClient.onAuthStateChanged = { [weak self] id in
            Task { @MainActor [weak self] in
                self?.syncAuthState(for: id)
            }
        }

        resetIncomplete = defaults.bool(forKey: Self.resetKey)
        if !resetIncomplete { loadPersistedState() }
        CoreL10n.preferredLanguage = settings.language
        restoreSetup()
        if resetIncomplete { panel = .setup }

        if !resetIncomplete, let envKey = ProcessInfo.processInfo.environment["VELA_OPENAI_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            try? secretStore.saveString(envKey, forKey: Self.openAIAPIKeyStoreKey)
        }
    }

    public var activeInstance: T3InstanceConfig? {
        if let activeInstanceId, let found = instances.first(where: { $0.id == activeInstanceId }) {
            return found
        }
        return instances.first
    }

    public var openAIAPIKey: String {
        get {
            _ = openAIAPIKeyRevision
            return resetIncomplete ? "" : (try? secretStore.loadString(forKey: Self.openAIAPIKeyStoreKey)) ?? ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                if trimmed.isEmpty {
                    try secretStore.delete(forKey: Self.openAIAPIKeyStoreKey)
                } else {
                    try secretStore.saveString(trimmed, forKey: Self.openAIAPIKeyStoreKey)
                }
                openAIKeySaveError = nil
            } catch {
                let ns = error as NSError
                Log.storage.error("Failed to save OpenAI API key domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                openAIKeySaveError = error.localizedDescription
            }
            openAIAPIKeyRevision &+= 1
        }
    }

    public var isActiveInstanceConnected: Bool {
        _ = authRevision
        guard let instance = activeInstance else { return false }
        return isInstanceAuthorized(instance)
    }

    /// Durable, opaque local account identifier for a configured server UUID.
    public func accountId(for serverId: UUID) -> String {
        if let existing = accountIds[serverId], !existing.isEmpty {
            return existing
        }
        if !resetIncomplete,
           let persisted = defaults.string(forKey: Self.accountIdKey(for: serverId)),
           !persisted.isEmpty {
            accountIds[serverId] = persisted
            return persisted
        }
        let created = UUID().uuidString.lowercased()
        if !resetIncomplete {
            accountIds[serverId] = created
            defaults.set(created, forKey: Self.accountIdKey(for: serverId))
        }
        return created
    }

    /// Active verified routine-task scope, or `nil` while signed out, unverified, or resetting.
    public var activeRoutineTaskScope: RoutineTaskScope? {
        _ = authRevision
        guard !resetIncomplete,
              let instance = activeInstance,
              isInstanceAuthorized(instance),
              let projectId = assistantProjectId,
              !projectId.isEmpty else {
            return nil
        }
        return RoutineTaskScope(
            serverId: instance.id,
            accountId: accountId(for: instance.id),
            projectId: projectId
        )
    }

    @discardableResult
    private func rotateAccountId(for serverId: UUID) -> String {
        let rotated = UUID().uuidString.lowercased()
        accountIds[serverId] = rotated
        if !resetIncomplete {
            defaults.set(rotated, forKey: Self.accountIdKey(for: serverId))
        }
        return rotated
    }

    private func removeAccountId(for serverId: UUID) {
        accountIds[serverId] = nil
        defaults.removeObject(forKey: Self.accountIdKey(for: serverId))
    }

    public func isInstanceAuthorized(_ instance: T3InstanceConfig) -> Bool {
        _ = authRevision
        return oauthClient.isAuthorized(instance: instance)
    }

    public func isInstanceSignedOut(_ instance: T3InstanceConfig) -> Bool {
        _ = authRevision
        return !oauthClient.isAuthorized(instance: instance) && oauthClient.isSignedOut(for: instance.id)
    }

    public func syncAuthState(for instanceId: UUID) {
        authRevision &+= 1
        if let instance = instances.first(where: { $0.id == instanceId }),
           !oauthClient.isAuthorized(instance: instance) {
            clientRegistry.invalidate(instanceId: instanceId)
            projectIdCache[instanceId] = nil
            if activeInstance?.id == instanceId {
                workspaceEpoch = UUID()
                assistantProjectId = nil
                workspaceCheck = .signedOut
                onActiveInstanceSignedOut?()
            }
        }
    }

    func mcpClient(for instance: T3InstanceConfig) -> T3MCPClient {
        clientRegistry.client(for: instance)
    }

    func cachedProjectId(for instanceId: UUID) -> String? {
        projectIdCache[instanceId]
    }

    func scratchIDs(for instance: T3InstanceConfig) -> Set<String> {
        Set(defaults.stringArray(forKey: "vela.scratch.\(instance.id)") ?? [])
    }

    func rememberScratch(_ id: String, for instance: T3InstanceConfig) {
        var ids = scratchIDs(for: instance)
        ids.insert(id)
        defaults.set(Array(ids), forKey: "vela.scratch.\(instance.id)")
    }

    func resolveAssistantProjectId(for instance: T3InstanceConfig, client: T3MCPClient) async throws -> String? {
        guard instance == activeInstance else { throw CancellationError() }
        if let cached = projectIdCache[instance.id] {
            workspaceCheck = .ready(cached)
            return cached
        }
        let wantedTitle = instance.assistantWorkspaceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wantedTitle.isEmpty else {
            workspaceCheck = .scratch
            return nil
        }
        let epoch = workspaceEpoch
        let projects: [T3Project]
        do {
            projects = try await client.listProjects(limit: 50)
        } catch {
            if epoch == workspaceEpoch, instance == activeInstance {
                workspaceCheck = .failure(error)
            }
            throw error
        }
        guard epoch == workspaceEpoch, instance == activeInstance else { throw CancellationError() }
        let match = WorkspaceCheck.match(wantedTitle, in: projects)
        workspaceCheck = match
        if case .ready(let id) = match {
            projectIdCache[instance.id] = id
            return id
        }
        if match == .scratch { return nil }
        throw T3MCPError.invalidResponse(match.message(language: settings.language))
    }

    public func refreshCapabilities(force: Bool = false) async {
        guard let instance = activeInstance, isInstanceAuthorized(instance) else { return }
        if !force, let cached = capabilitiesCache[instance.id],
           now().timeIntervalSince(cached.fetchedAt) < Self.capabilitiesTTL {
            if providerCapabilities != cached.capabilities {
                providerCapabilities = cached.capabilities
            }
            return
        }
        let epoch = workspaceEpoch
        do {
            let caps = try await mcpClient(for: instance).fetchCapabilities()
            guard epoch == workspaceEpoch else { return }
            capabilitiesCache[instance.id] = (caps, now())
            providerCapabilities = caps
            if let saved = settings.defaultModelSelection, !saved.isAvailable(in: caps), !caps.isEmpty {
                settings.defaultModelSelection = nil
                persistState()
            }
        } catch is CancellationError {
            return
        } catch {
            let ns = error as NSError
            let host = instance.mcpURL?.host ?? "unknown"
            Log.mcp.warning("Failed to refresh capabilities host=\(host, privacy: .private) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
        }
    }

    // MARK: - Setup State

    func restoreSetup() {
        // An installation with saved servers predating the guide has already completed setup.
        let resume = defaults.object(forKey: Self.guideKey) as? Bool ?? instances.isEmpty
        defaults.set(resume, forKey: Self.guideKey)
        if resume { panel = .setup }
    }

    func startConnection() {
        guard !resetIncomplete else { return }
        leaveSetup(for: .connect)
    }

    func finishConnection() async {
        guard panel == .connect, let server = activeInstance else { return }
        let epoch = workspaceEpoch
        await checkSetup()
        guard !Task.isCancelled, panel == .connect, workspaceEpoch == epoch,
              activeInstance == server, case .ready(let projectID) = workspaceCheck else { return }
        // The feed refresh immediately following verification can reuse this lookup.
        projectIdCache[server.id] = projectID
        assistantProjectId = projectID
        panel = nil
    }

    func reopenSetup() {
        defaults.set(true, forKey: Self.guideKey)
        workspaceCheck = .checking
        panel = .setup
    }

    func leaveSetup(for next: AppPanel? = nil) {
        defaults.set(false, forKey: Self.guideKey)
        panel = next
    }

    /// Check only MCP access and the requested project. No prompt or tool probe is needed.
    func checkSetup() async {
        guard let server = activeInstance, isInstanceAuthorized(server) else {
            workspaceCheck = .signedOut
            return
        }
        let epoch = workspaceEpoch
        workspaceCheck = .checking
        let result: WorkspaceCheck
        do {
            let projects = try await mcpClient(for: server).listProjects(limit: 50)
            result = .match(server.assistantWorkspaceTitle, in: projects)
        } catch {
            result = .failure(error)
        }
        guard !Task.isCancelled, epoch == workspaceEpoch, server == activeInstance else { return }
        workspaceCheck = result
    }

    // MARK: - Instance Management

    func saveServer(_ draft: T3InstanceConfig, replacing oldID: UUID?, token: String?) throws -> T3InstanceConfig {
        guard !resetIncomplete else { throw CancellationError() }
        guard draft.mcpURL != nil else { throw T3MCPError.invalidURL }
        var config = draft
        let old = instances.first { $0.id == oldID }
        let changedOrigin = old.map { !$0.hasSameOrigin(as: config) } ?? false
        if changedOrigin { config.id = UUID() }
        let previousAuthorized = isActiveInstanceConnected
        var replacingToken = false
        if config.authMode == .bearerToken {
            let value = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !value.isEmpty {
                replacingToken = oauthClient.loadBearerToken(for: config.id) != value
                try oauthClient.saveBearerToken(value, for: config.id)
                authRevision &+= 1
            } else if changedOrigin || old?.authMode != .bearerToken || !isInstanceAuthorized(config) {
                throw T3OAuthError.notAuthorized
            }
        }
        let wasActive = oldID != nil && oldID == activeInstanceId
        if let old, let index = instances.firstIndex(where: { $0.id == old.id }) {
            if changedOrigin {
                forgetServer(old.id)
                _ = accountId(for: config.id)
            } else if old.mcpURL != config.mcpURL || old.authMode != config.authMode || replacingToken
                        || old.assistantWorkspaceTitle != config.assistantWorkspaceTitle {
                clearAccountState(old.id)
            }
            clientRegistry.invalidate(instanceId: old.id)
            projectIdCache[old.id] = nil
            instances[index] = config
        } else {
            _ = accountId(for: config.id)
            instances.append(config)
        }
        if wasActive || activeInstanceId == nil || (!previousAuthorized && isInstanceAuthorized(config)) {
            activate(config)
        } else {
            persistState()
        }
        return config
    }

    private func forgetServer(_ id: UUID) {
        clientRegistry.invalidate(instanceId: id)
        projectIdCache[id] = nil
        capabilitiesCache[id] = nil
        oauthClient.clearAuth(for: id)
        authRevision &+= 1
        defaults.removeObject(forKey: "vela.model.\(id)")
        clearAccountState(id, removingServer: true)
    }

    func clearAccountState(_ id: UUID, removingServer: Bool = false) {
        defaults.removeObject(forKey: "vela.scratch.\(id)")
        projectIdCache[id] = nil
        capabilitiesCache[id] = nil
        if removingServer {
            removeAccountId(for: id)
        } else {
            _ = rotateAccountId(for: id)
        }
        if activeInstanceId == id {
            workspaceEpoch = UUID()
            assistantProjectId = nil
        }
        onServerCleared?(id)
    }

    public func removeInstance(_ instance: T3InstanceConfig) {
        instances.removeAll { $0.id == instance.id }
        forgetServer(instance.id)
        if activeInstanceId == instance.id {
            activate(instances.first(where: isInstanceAuthorized) ?? instances.first)
        } else {
            persistState()
        }
    }

    public func selectInstance(_ instance: T3InstanceConfig) {
        guard instances.contains(instance) else { return }
        activate(instance)
    }

    func activate(_ server: T3InstanceConfig?, continuingVoice: Bool = false) {
        workspaceCheck = .checking
        workspaceEpoch = UUID()
        activeInstanceId = server?.id
        if let server {
            projectIdCache[server.id] = nil
            capabilitiesCache[server.id] = nil
        }
        assistantProjectId = nil
        providerCapabilities = []
        settings.defaultModelSelection = server.flatMap {
            defaults.data(forKey: "vela.model.\($0.id)")
        }.flatMap { try? JSONDecoder().decode(T3ModelSelection.self, from: $0) }
        persistState()
        onServerActivated?(server, continuingVoice)
    }

    public func connectInstanceOAuth(_ instance: T3InstanceConfig) async throws {
        let redirector = LoopbackOAuthRedirector()
        defer { redirector.stop() }
        let loopbackRedirectURI = try await redirector.start()
        guard instances.contains(instance) else { throw CancellationError() }

        let pending = try await oauthClient.beginAuthorization(for: instance, redirectURI: loopbackRedirectURI)
        guard instances.contains(instance) else { throw CancellationError() }
        let callbackURL = try await oauthPresenter.authenticate(url: pending.authorizationURL)
        guard instances.contains(instance) else { throw CancellationError() }
        _ = try await oauthClient.completeAuthorization(callbackURL: callbackURL, pending: pending, for: instance)
        clearAccountState(instance.id)
        clientRegistry.invalidate(instanceId: instance.id)
        projectIdCache[instance.id] = nil
        guard instances.contains(instance) else { throw CancellationError() }
        authRevision &+= 1
        if !isActiveInstanceConnected || activeInstanceId == instance.id {
            activate(instance)
        }
    }

    public func testConnection(for instance: T3InstanceConfig, bearerToken: String = "") async throws -> String {
        guard instance.mcpURL != nil else { throw T3MCPError.invalidURL }
        let original = instances.first { $0.id == instance.id }
        let auth: T3OAuthClient
        if instance.authMode == .bearerToken, !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            auth = T3OAuthClient(secretStore: InMemorySecretStore(), session: session)
            try auth.saveBearerToken(bearerToken, for: instance.id)
        } else {
            guard let original, original.authMode == instance.authMode, original.hasSameOrigin(as: instance) else {
                throw T3OAuthError.notAuthorized
            }
            auth = oauthClient
        }
        let info = MCPClientRegistry.appClientInfo()
        let client = T3MCPClient(
            instance: instance,
            oauthClient: auth,
            session: session,
            clientName: info.name,
            clientVersion: info.version
        )
        let projects = try await client.listProjects(limit: 50)
        return WorkspaceCheck.match(instance.assistantWorkspaceTitle, in: projects)
            .message(language: settings.language)
    }

    public func saveSettings(_ updated: VoiceAppSettings) {
        let languageOrEngineChanged = updated.language != settings.language
            || updated.sttEngine != settings.sttEngine
            || updated.silenceTimeoutSeconds != settings.silenceTimeoutSeconds
        settings = updated
        if let selection = settings.defaultModelSelection, !providerCapabilities.isEmpty,
           !selection.isAvailable(in: providerCapabilities) {
            settings.defaultModelSelection = nil
        }
        persistState()
        onSettingsSaved?(languageOrEngineChanged)
    }

    // MARK: - Local Reset

    func beginReset() -> [UUID] {
        defaults.set(true, forKey: Self.resetKey)
        resetIncomplete = true
        installationID = UUID()
        workspaceEpoch = UUID()
        let servers = instances.map(\.id)
        pendingResetServers.formUnion(servers)
        for id in pendingResetServers { clientRegistry.invalidate(instanceId: id) }
        projectIdCache.removeAll()
        capabilitiesCache.removeAll()
        accountIds.removeAll()
        instances = []
        activeInstanceId = nil
        assistantProjectId = nil
        providerCapabilities = []
        settings = VoiceAppSettings()
        openAIAPIKeyRevision &+= 1
        authRevision &+= 1
        return Array(pendingResetServers)
    }

    func prepareResetCleanup() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("vela.") && key != Self.resetKey {
            defaults.removeObject(forKey: key)
        }
        reopenSetup()
    }

    func finishReset(servers: [UUID], storageCleared: Bool) {
        prepareResetCleanup()
        let allServers = Array(pendingResetServers.union(servers))
        var credentialsCleared = false
        do {
            try oauthClient.resetCredentials(for: allServers)
            credentialsCleared = true
        } catch {
            credentialsCleared = false
        }
        authRevision &+= 1
        openAIAPIKeyRevision &+= 1
        guard storageCleared && credentialsCleared else {
            // Keep the guide locked on Retry until both task storage and credentials are cleared.
            return
        }
        pendingResetServers.removeAll()
        defaults.removeObject(forKey: Self.resetKey)
        resetIncomplete = false
    }

    // MARK: - Persistence

    private func loadPersistedState() {
        if let data = defaults.data(forKey: Self.instancesKey) {
            do {
                instances = try JSONDecoder().decode([T3InstanceConfig].self, from: data)
            } catch {
                let ns = error as NSError
                Log.storage.error("Failed to decode persisted servers domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                instances = []
            }
        }
        for instance in instances {
            _ = accountId(for: instance.id)
        }

        if let idStr = defaults.string(forKey: Self.activeInstanceKey),
           let uuid = UUID(uuidString: idStr),
           instances.contains(where: { $0.id == uuid }) {
            activeInstanceId = uuid
        } else {
            activeInstanceId = instances.first?.id
        }

        if let data = defaults.data(forKey: Self.settingsKey) {
            do {
                settings = try JSONDecoder().decode(VoiceAppSettings.self, from: data)
            } catch {
                let ns = error as NSError
                Log.storage.error("Failed to decode persisted settings domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
        }
        // Never migrate an explicitly saved voice preference back to a product default.
        if let id = activeInstanceId, let model = settings.defaultModelSelection,
           defaults.data(forKey: "vela.model.\(id)") == nil {
            defaults.set(try? JSONEncoder().encode(model), forKey: "vela.model.\(id)")
        }
    }

    func persistState() {
        if let data = try? JSONEncoder().encode(instances) {
            defaults.set(data, forKey: Self.instancesKey)
        }
        defaults.set(activeInstanceId?.uuidString, forKey: Self.activeInstanceKey)
        if let id = activeInstanceId {
            let data = settings.defaultModelSelection.flatMap { try? JSONEncoder().encode($0) }
            defaults.set(data, forKey: "vela.model.\(id)")
        }
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Self.settingsKey)
        }
    }
}
