import Foundation

public enum T3MCPError: Error, LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case unauthorized
    case invalidResponse(String)
    case rpcError(Int, String)
    case toolError(String)

    public var errorDescription: String? {
        localizedDescription(for: CoreL10n.preferredLanguage)
    }

    public func localizedDescription(for language: VoiceLanguage) -> String {
        switch self {
        case .invalidURL:
            return CoreL10n.string("Invalid T3 Code MCP URL.", language: language)
        case .httpError(let status, let body):
            return CoreL10n.string("T3 Code MCP HTTP \(status): \(body)", language: language)
        case .unauthorized:
            return CoreL10n.string("Unauthorized (401). Please reconnect this T3 Code instance in Settings.", language: language)
        case .invalidResponse(let detail):
            return CoreL10n.string("Invalid MCP response: \(detail)", language: language)
        case .rpcError(let code, let message):
            return CoreL10n.string("MCP RPC error (\(code)): \(message)", language: language)
        case .toolError(let message):
            return CoreL10n.string("T3 tool error: \(message)", language: language)
        }
    }
}

public protocol T3MCPClientProtocol: Sendable {
    var instance: T3InstanceConfig { get }
    func listProjects(limit: Int) async throws -> [T3Project]
    func listThreads(projectId: String?, statuses: [String]?, titleContains: String?, limit: Int) async throws -> [T3ThreadSummary]
    func searchThreads(query: String, projectId: String?, limit: Int) async throws -> [T3ThreadSummary]
    func readThread(threadId: String, limit: Int) async throws -> T3ThreadDetail
    func startTask(
        title: String,
        message: String,
        projectId: String?,
        scratch: Bool,
        useWorktree: Bool,
        runtimeMode: T3RuntimeMode?,
        modelSelection: T3ModelSelection?,
        generateTitle: Bool
    ) async throws -> T3LaunchedThread
    func sendToThread(threadId: String, message: String, mode: String) async throws -> String
    func controlRun(threadId: String, projectId: String, runId: String, action: T3RunAction,
                    clientRequestId: String) async throws -> T3RunOutcome
    func organizeThread(threadId: String, action: T3ThreadOrganizeAction) async throws -> String
    func fetchCapabilities() async throws -> [T3ProviderCapability]
    func configureThread(threadId: String, modelSelection: T3ModelSelection) async throws -> String
    func listScheduledTasks(projectId: String?) async throws -> [T3ScheduledRoutine]
    func upsertScheduledTask(
        scheduledTaskId: String?,
        projectId: String?,
        title: String?,
        prompt: String?,
        schedule: T3RoutineSchedule?,
        enabled: Bool?
    ) async throws -> String
    func deleteScheduledTask(scheduledTaskId: String) async throws -> String
}

/// Sendable JSON representation used across the `T3MCPClient` actor boundary.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(foundation value: Any) {
        if value is NSNull {
            self = .null
        } else if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                self = .bool(num.boolValue)
            } else if let intVal = value as? Int, Double(intVal) == num.doubleValue {
                self = .int(intVal)
            } else {
                self = .double(num.doubleValue)
            }
        } else if let str = value as? String {
            self = .string(str)
        } else if let arr = value as? [Any] {
            self = .array(arr.map(JSONValue.init(foundation:)))
        } else if let dict = value as? [String: Any] {
            self = .object(dict.mapValues(JSONValue.init(foundation:)))
        } else {
            self = .string(String(describing: value))
        }
    }

    public var foundationValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map(\.foundationValue)
        case .object(let o): return o.mapValues(\.foundationValue)
        }
    }
}

public struct T3LaunchedThread: Codable, Equatable, Sendable {
    public let threadId: String?
    public let title: String
    public let status: String?
    public let rawSummary: String
    public let runId: String?
    public let projectId: String?
    public let settled: Bool?
    public let settledAt: String?
    public let archived: Bool?

    public init(
        threadId: String?,
        title: String,
        status: String?,
        rawSummary: String,
        runId: String? = nil,
        projectId: String? = nil,
        settled: Bool? = nil,
        settledAt: String? = nil,
        archived: Bool? = nil
    ) {
        self.threadId = threadId
        self.title = title
        self.status = status
        self.rawSummary = rawSummary
        self.runId = runId
        self.projectId = projectId
        self.settled = settled
        self.settledAt = settledAt
        self.archived = archived
    }
}

public struct T3ThreadOrganizeReceipt: Equatable, Sendable {
    public let threadId: String
    public let projectId: String?
    public let action: T3ThreadOrganizeAction
    public let settled: Bool?
    public let settledAt: String?
    public let archived: Bool?
    public let archivedAt: String?
    public let updatedAt: String?
    public let rawSummary: String

    public init(
        threadId: String,
        projectId: String? = nil,
        action: T3ThreadOrganizeAction,
        settled: Bool? = nil,
        settledAt: String? = nil,
        archived: Bool? = nil,
        archivedAt: String? = nil,
        updatedAt: String? = nil,
        rawSummary: String = ""
    ) {
        self.threadId = threadId
        self.projectId = projectId
        self.action = action
        self.settled = settled
        self.settledAt = settledAt
        self.archived = archived
        self.archivedAt = archivedAt
        self.updatedAt = updatedAt
        self.rawSummary = rawSummary
    }
}

public enum T3LaunchLookupResult: Equatable, Sendable {
    case matched(T3ThreadSummary)
    case notFound
    case ambiguous(count: Int)
}

/// Streamable HTTP MCP (JSON-RPC 2.0) client for a single T3 Code instance.
public actor T3MCPClient: T3MCPClientProtocol {
    public nonisolated let instance: T3InstanceConfig
    public nonisolated let clientName: String
    public nonisolated let clientVersion: String
    private let oauthClient: T3OAuthClient
    private let credentials: UInt64
    private let session: URLSession
    private var mcpSessionId: String?
    private var nextRequestId: Int = 1
    private var isInitialized: Bool = false
    private var initializing: Task<Void, Error>?
    var cachedRunControlSupport: (steer: Bool, interrupt: Bool)?

    public init(
        instance: T3InstanceConfig,
        oauthClient: T3OAuthClient,
        session: URLSession = .shared,
        clientName: String = "vela-core",
        clientVersion: String = "0.0.0"
    ) {
        self.instance = instance
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.oauthClient = oauthClient
        self.credentials = oauthClient.credentialGeneration(for: instance.id)
        self.session = session
    }

    public func resetSession() {
        let host = instance.mcpURL?.host ?? "unknown"
        Log.mcp.info("Resetting MCP session for host=\(host, privacy: .private)")
        mcpSessionId = nil
        isInitialized = false
        cachedRunControlSupport = nil
    }

    public func ensureInitialized() async throws {
        if isInitialized { return }
        if let initializing { return try await initializing.value }
        let task = Task { try await self.initializeSession() }
        initializing = task
        defer { initializing = nil }
        try await task.value
    }

    private func initializeSession() async throws {
        let host = instance.mcpURL?.host ?? "unknown"
        Log.mcp.info("Initializing MCP session for host=\(host, privacy: .private)")
        let params: [String: Any] = [
            "protocolVersion": "2025-03-26",
            "capabilities": [:],
            "clientInfo": [
                "name": clientName,
                "version": clientVersion
            ]
        ]
        _ = try await sendRPC(method: "initialize", params: params, expectResponse: true)
        _ = try await sendRPC(method: "notifications/initialized", params: nil, expectResponse: false)
        isInitialized = true
        Log.mcp.info("Initialized MCP session for host=\(host, privacy: .private)")
    }

    public func callTool(name: String, arguments: [String: JSONValue]) async throws -> JSONValue {
        let raw = try await callToolRaw(name: name, arguments: arguments.mapValues(\.foundationValue))
        return JSONValue(foundation: raw)
    }

    func callToolRaw(name: String, arguments: [String: Any]) async throws -> Any {
        var args = arguments
        if ["t3_thread_launch", "t3_thread_send", "schedule_task"].contains(name), args["clientRequestId"] == nil {
            args["clientRequestId"] = UUID().uuidString
        }
        let params: [String: Any] = ["name": name, "arguments": args]
        try await ensureInitialized()
        try Task.checkCancellation()
        let isNonIdempotent = name == "run_scheduled_task_now"
            || (name == "t3_pending_request" && args["action"] as? String == "respond")
        let previousSession = mcpSessionId
        let result: Any
        do {
            result = try await sendRPC(
                method: "tools/call",
                params: params,
                expectResponse: true,
                allowUnauthorizedRetry: !isNonIdempotent
            )
        } catch T3MCPError.httpError(404, let body) where previousSession != nil {
            // A rejected MCP session did not execute the tool. Keep its original request ID.
            if mcpSessionId == previousSession { resetSession() }
            // These writes either lack an idempotency key or require a new preflight.
            if isNonIdempotent {
                throw T3MCPError.httpError(404, body)
            }
            try await ensureInitialized()
            try Task.checkCancellation()
            result = try await sendRPC(
                method: "tools/call",
                params: params,
                expectResponse: true,
                allowUnauthorizedRetry: !isNonIdempotent
            )
        }
        return try Self.extractToolPayload(from: result)
    }

    public func listProjects(limit: Int = 30) async throws -> [T3Project] {
        let payload = try await callToolRaw(name: "t3_project_list", arguments: ["limit": limit])
        let rawList: [[String: Any]]
        if let arr = payload as? [[String: Any]] {
            rawList = arr
        } else if let dict = payload as? [String: Any],
                  let rows = (dict["projects"] ?? dict["items"]) as? [[String: Any]] {
            rawList = rows
        } else {
            throw T3MCPError.invalidResponse("Could not verify the workspace list.")
        }

        return try rawList.map { item in
            let id = (item["id"] as? String) ?? (item["projectId"] as? String) ?? ""
            guard !id.isEmpty else { throw T3MCPError.invalidResponse("Missing workspace ID.") }
            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? id
            let workspaceRoot = item["workspaceRoot"] as? String
            return T3Project(id: id, title: title, workspaceRoot: workspaceRoot)
        }
    }

    public func listThreads(
        projectId: String? = nil,
        statuses: [String]? = nil,
        titleContains: String? = nil,
        limit: Int = 15
    ) async throws -> [T3ThreadSummary] {
        var args: [String: Any] = ["limit": limit]
        if let projectId, !projectId.isEmpty {
            args["projectId"] = projectId
        } else {
            args["allProjects"] = true
        }
        if let statuses, !statuses.isEmpty {
            args["statuses"] = statuses
        }
        if let titleContains, !titleContains.isEmpty {
            args["titleContains"] = titleContains
        }

        let payload = try await callToolRaw(name: "t3_thread_list", arguments: args)
        return Self.parseThreadList(payload)
    }

    /// Scoped read-only lookup for an uncertain `t3_thread_launch` by `projectId` and `clientRequestId`.
    /// Accepts only a single verified match in `projectId`; never falls back to title matching.
    public func lookupLaunchedThread(
        projectId: String,
        clientRequestId: String,
        limit: Int = 10
    ) async throws -> T3LaunchLookupResult {
        let trimmedProject = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRequestId = clientRequestId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedProject.isEmpty, !trimmedRequestId.isEmpty else {
            throw T3MCPError.invalidResponse("Missing workspace or request ID for launch lookup.")
        }
        let payload = try await callToolRaw(
            name: "t3_thread_list",
            arguments: [
                "projectId": trimmedProject,
                "clientRequestId": trimmedRequestId,
                "limit": max(2, limit)
            ]
        )
        return try Self.parseLaunchLookupResult(
            payload,
            expectedProjectId: trimmedProject,
            expectedClientRequestId: trimmedRequestId
        )
    }

    public func searchThreads(query: String, projectId: String? = nil, limit: Int = 10) async throws -> [T3ThreadSummary] {
        var args: [String: Any] = ["query": query, "limit": limit]
        if let projectId, !projectId.isEmpty {
            args["projectId"] = projectId
        }
        let payload = try await callToolRaw(name: "t3_thread_search", arguments: args)
        var seen = Set<String>()
        return Self.parseThreadList(payload).filter { seen.insert($0.id).inserted }
    }

    public func readThread(threadId: String, limit: Int = 6) async throws -> T3ThreadDetail {
        try await readPage(threadId: threadId, limit: limit)
    }

    public func readPage(
        threadId: String,
        limit: Int,
        beforePosition: Int? = nil,
        runLimit: Int = 32,
        verifyingProjectId: String? = nil
    ) async throws -> T3ThreadDetail {
        guard !threadId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw T3MCPError.invalidResponse("Missing conversation ID.")
        }
        var arguments: [String: Any] = [
            "threadId": threadId, "view": "messages", "limit": limit, "runLimit": runLimit, "maxCharsPerItem": 20_000
        ]
        if let beforePosition { arguments["beforePosition"] = beforePosition }
        let payload: Any
        do {
            payload = try await callToolRaw(name: "t3_thread_read", arguments: arguments)
        } catch let error as T3MCPError {
            // Older message-only hosts may reject the optional run history limit.
            switch error {
            case .rpcError(-32602, let message), .toolError(let message):
                guard message.localizedCaseInsensitiveContains("runLimit") else { throw error }
            default: throw error
            }
            arguments.removeValue(forKey: "runLimit")
            payload = try await callToolRaw(name: "t3_thread_read", arguments: arguments)
        }
        guard let dict = payload as? [String: Any] else {
            throw T3MCPError.invalidResponse("Missing conversation details.")
        }
        let meta = dict["thread"] as? [String: Any]
        let ids = [meta?["threadId"], meta?["id"], dict["threadId"], dict["id"]].compactMap { $0 }
        guard ids.allSatisfy({ $0 as? String == threadId }) else {
            throw T3MCPError.invalidResponse("Unexpected conversation.")
        }
        if let verifyingProjectId {
            let projects = [meta?["projectId"], dict["projectId"]].compactMap { $0 }
            guard !ids.isEmpty, !projects.isEmpty, projects.allSatisfy({ $0 as? String == verifyingProjectId }) else {
                throw T3MCPError.invalidResponse("Could not verify the conversation’s workspace.")
            }
        }
        return Self.parseThreadDetail(threadId: threadId, dict: dict)
    }

    public func fullText(
        of message: T3ThreadMessage,
        threadId: String,
        projectId: String? = nil,
        runId: String? = nil
    ) async throws -> String {
        var text = message.text
        var nextOffset = message.nextTextOffset
        var truncated = message.isTruncated
        let expectedRunId = runId ?? (projectId == nil ? nil : message.runId)
        var previousOffset = 0
        let maxChunks = 64
        var chunks = 0

        while truncated {
            guard let current = nextOffset, current > previousOffset else {
                throw T3MCPError.invalidResponse("The server omitted or did not advance the next part of this message.")
            }
            chunks += 1
            guard chunks <= maxChunks else {
                throw T3MCPError.invalidResponse("Message continuation exceeded the maximum page count.")
            }
            try Task.checkCancellation()
            guard let item = message.itemId, !item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw T3MCPError.invalidResponse("Missing message ID.")
            }
            let payload = try await callToolRaw(name: "t3_thread_read", arguments: [
                "threadId": threadId, "view": "messages", "itemId": item, "textOffset": current, "maxCharsPerItem": 20_000
            ])
            guard let dict = payload as? [String: Any] else {
                throw T3MCPError.invalidResponse("Could not retrieve the rest of the message.")
            }
            if let view = dict["view"] as? String, view != "messages" {
                throw T3MCPError.invalidResponse("Unexpected message continuation view.")
            }
            let threadMeta = dict["thread"] as? [String: Any]
            let returnedThreadId = (threadMeta?["threadId"] ?? threadMeta?["id"] ?? dict["threadId"]) as? String
            let returnedProjectId = (threadMeta?["projectId"] ?? dict["projectId"]) as? String
            if let returnedThreadId, returnedThreadId != threadId {
                throw T3MCPError.invalidResponse("Unexpected conversation in message continuation.")
            }
            if let projectId {
                guard returnedThreadId == threadId, returnedProjectId == projectId else {
                    throw T3MCPError.invalidResponse("Could not verify project or thread in message continuation.")
                }
            }

            let rawItems = (dict["items"] as? [[String: Any]]) ?? (dict["messages"] as? [[String: Any]]) ?? []
            let matches = rawItems.filter { raw in
                let legacyId = projectId == nil ? raw["messageId"] as? String : nil
                let candidateId = (raw["itemId"] as? String) ?? legacyId ?? (raw["id"] as? String)
                return candidateId == item
            }
            guard matches.count == 1, let matched = matches.first else {
                throw T3MCPError.invalidResponse("Could not verify the requested message item.")
            }
            if let expectedRunId {
                guard matched["runId"] as? String == expectedRunId else {
                    throw T3MCPError.invalidResponse("Unexpected run in message continuation.")
                }
            }
            if let expectedPosition = message.position, let rawPosition = matched["position"], !(rawPosition is NSNull) {
                guard let returnedPosition = Self.strictInt(rawPosition), returnedPosition == expectedPosition else {
                    throw T3MCPError.invalidResponse("Unexpected message position in continuation.")
                }
            }
            if projectId != nil {
                if let type = matched["type"] as? String, type != message.role {
                    throw T3MCPError.invalidResponse("Unexpected message type in continuation.")
                }
                if let sourceThreadId = matched["sourceThreadId"] as? String, sourceThreadId != threadId {
                    throw T3MCPError.invalidResponse("Unexpected inherited message in continuation.")
                }
                if let visibility = matched["visibility"] as? String, visibility != "local" {
                    throw T3MCPError.invalidResponse("Unexpected non-local message in continuation.")
                }
                if let status = matched["status"] as? String, status != "completed" {
                    throw T3MCPError.invalidResponse("Message continuation is not completed.")
                }
            }
            guard let chunkText = (matched["text"] as? String) ?? (matched["content"] as? String) else {
                throw T3MCPError.invalidResponse("Missing text in message continuation.")
            }

            let returnedNextOffset: Int?
            if let rawOffset = matched["nextTextOffset"], !(rawOffset is NSNull) {
                guard let parsedOffset = Self.strictInt(rawOffset), parsedOffset > current else {
                    throw T3MCPError.invalidResponse("Message continuation offset did not advance.")
                }
                returnedNextOffset = parsedOffset
            } else {
                returnedNextOffset = nil
            }

            let returnedTruncated: Bool?
            if let rawTruncated = matched["textTruncated"], !(rawTruncated is NSNull) {
                guard let parsedTruncated = Self.strictBool(rawTruncated) else {
                    throw T3MCPError.invalidResponse("Invalid truncation flag in message continuation.")
                }
                returnedTruncated = parsedTruncated
            } else {
                returnedTruncated = nil
            }

            text += chunkText
            previousOffset = current
            nextOffset = returnedNextOffset
            truncated = returnedNextOffset != nil || returnedTruncated == true
        }
        return text
    }

    static func strictInt(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        guard let intValue = value as? Int, Double(intValue) == number.doubleValue else { return nil }
        return intValue
    }

    static func strictBool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // Only an explicit flag or a valid timestamp can establish a state change.
    private static func parseState(
        _ key: String, primary: [String: Any]?, fallback: [String: Any]? = nil
    ) -> (Bool?, String?) {
        let flags = [primary?[key], fallback?[key]].compactMap { $0 }.filter { !($0 is NSNull) }
        let dates = [primary?[key + "At"], fallback?[key + "At"]].compactMap { $0 }.filter { !($0 is NSNull) }
        let flag = flags.first.flatMap(strictBool)
        let date = dates.first.flatMap(nonEmptyString)
        guard flags.allSatisfy({ strictBool($0) != nil && strictBool($0) == flag }),
              dates.allSatisfy({ value in
                  guard let raw = nonEmptyString(value), case .timestamp = RoutineTaskDueDate.parse(raw) else { return false }
                  return raw == date
              }),
              flag != false || date == nil else { return (nil, nil) }
        return (flag ?? (date == nil ? nil : true), date)
    }

    // Unlike settled/archived, a timestamp-only snooze must NOT coerce snoozedState to true
    // because an expired snoozedUntil timestamp must evaluate as not snoozed.
    private static func parseSnoozeState(
        primary: [String: Any]?, fallback: [String: Any]? = nil
    ) -> (Bool?, String?) {
        let flags = [primary?["snoozed"], fallback?["snoozed"]].compactMap { $0 }.filter { !($0 is NSNull) }
        let dates = [primary?["snoozedUntil"], fallback?["snoozedUntil"]].compactMap { $0 }.filter { !($0 is NSNull) }
        let flag = flags.first.flatMap(strictBool)
        let date = dates.first.flatMap(nonEmptyString)
        guard flags.allSatisfy({ strictBool($0) != nil && strictBool($0) == flag }),
              dates.allSatisfy({ value in
                  guard let raw = nonEmptyString(value), case .timestamp = RoutineTaskDueDate.parse(raw) else { return false }
                  return raw == date
              }),
              flag != false || date == nil else { return (nil, nil) }
        return (flag, date)
    }

    // The full T3 thread schema omits an empty pendingBackgroundTasks array.
    // Older, reduced responses without run metadata cannot prove the same thing.
    static func pendingWork(in thread: [String: Any]) -> Int? {
        if let value = thread["pendingBackgroundTasks"] { return (value as? [[String: Any]])?.count }
        guard thread["pendingRequestCount"] is Int, thread["runCount"] is Int,
              thread["itemCount"] is Int, thread["activeRunId"] != nil, thread["latestRunId"] != nil,
              thread["threadId"] is String, thread["projectId"] is String else { return nil }
        return 0
    }

    public static func parseThreadDetail(threadId: String, dict: [String: Any]) -> T3ThreadDetail {
        let threadMeta = dict["thread"] as? [String: Any]
        let title = (threadMeta?["title"] as? String) ?? (dict["title"] as? String)
        let status = (threadMeta?["status"] as? String) ?? (dict["status"] as? String)
        let latestRunId = (threadMeta?["latestRunId"] as? String) ?? (dict["latestRunId"] as? String)
        let providerInstanceId = (threadMeta?["providerInstanceId"] as? String) ?? (dict["providerInstanceId"] as? String)
        let model = (threadMeta?["model"] as? String) ?? (dict["model"] as? String)

        let rawItems = (dict["items"] as? [[String: Any]]) ?? (dict["messages"] as? [[String: Any]]) ?? []
        let sortedItems = rawItems.sorted { lhs, rhs in
            let lPos = lhs["position"] as? Int
            let rPos = rhs["position"] as? Int
            if let lPos, let rPos { return lPos < rPos }
            return false
        }

        let messages: [T3ThreadMessage] = sortedItems.compactMap { item in
            let itemId = (item["itemId"] as? String) ?? (item["messageId"] as? String) ?? (item["id"] as? String)
            let role = (item["role"] as? String)
                ?? (item["type"] as? String)
                ?? (item["kind"] as? String)
                ?? "assistant"
            let allowed = ["user", "user_message", "assistant", "assistant_message", "agent", "agent_message", "model"]
            guard allowed.contains(role.lowercased()) else { return nil }
            if let type = item["type"] as? String, type != "message", !allowed.contains(type.lowercased()) {
                return nil
            }
            let rawText = (item["text"] as? String) ?? (item["content"] as? String) ?? ""
            let names = (item["attachments"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
            // Some T3 timeline versions omit file descriptors on attachment-only messages.
            let emptyUserMessage = role == "user_message" && item["messageId"] is String && item["text"] as? String == ""
            guard !rawText.isEmpty || names?.isEmpty == false || emptyUserMessage else { return nil }
            return T3ThreadMessage(
                itemId: itemId,
                role: role,
                text: rawText,
                createdAt: (item["createdAt"] as? String) ?? (item["updatedAt"] as? String),
                position: item["position"] as? Int,
                runId: item["runId"] as? String,
                nextTextOffset: item["nextTextOffset"] as? Int,
                textTruncated: item["textTruncated"] as? Bool, attachmentNames: names
            )
        }

        let (settled, settledAt) = Self.parseState("settled", primary: threadMeta, fallback: dict)
        let (archived, archivedAt) = Self.parseState("archived", primary: threadMeta, fallback: dict)
        let (snoozed, snoozedUntil) = Self.parseSnoozeState(primary: threadMeta, fallback: dict)
        var detail = T3ThreadDetail(
            threadId: threadId,
            title: title,
            status: status,
            latestRunId: latestRunId,
            providerInstanceId: providerInstanceId,
            model: model,
            messages: messages,
            earlierPosition: dict["earlierPosition"] as? Int,
            projectId: (threadMeta?["projectId"] as? String) ?? (dict["projectId"] as? String),
            updatedAt: Self.nonEmptyString(threadMeta?["updatedAt"]) ?? Self.nonEmptyString(dict["updatedAt"]),
            branch: Self.nonEmptyString(threadMeta?["branch"]) ?? Self.nonEmptyString(dict["branch"]),
            settled: settled,
            settledAt: settledAt,
            archived: archived,
            archivedAt: archivedAt,
            snoozed: snoozed,
            snoozedUntil: snoozedUntil,
            pinned: threadMeta?["pinned"].flatMap(Self.strictBool) ?? dict["pinned"].flatMap(Self.strictBool)
        )
        detail.hasMore = dict["hasMore"].flatMap(Self.strictBool)
        detail.activeRunId = threadMeta?["activeRunId"] as? String
        detail.itemCount = threadMeta?["itemCount"] as? Int
        detail.pendingRequestCount = threadMeta?["pendingRequestCount"] as? Int
        detail.pendingQuestionRequestIds = threadMeta?["pendingQuestionRequestIds"] as? [String]
        if let threadMeta { detail.pendingWorkCount = Self.pendingWork(in: threadMeta) }
        if let rows = dict["recentRuns"] as? [[String: Any]] {
            let grouped = Dictionary(grouping: rows) { $0["runId"] as? String ?? "" }
            let unique = grouped.filter { !$0.key.isEmpty && $0.value.count == 1 }
            detail.runStatuses = unique.compactMapValues { $0.first?["status"] as? String }
            let ordinals = unique.compactMapValues { row in
                row.first?["ordinal"].flatMap(Self.strictInt)
            }
            if !ordinals.isEmpty {
                detail.runOrdinals = ordinals
            }
        }
        return detail
    }

    public func upload(_ file: T3Attachment) async throws -> T3UploadedAttachment {
        let payload = try await callToolRaw(name: "t3_attachment_prepare_upload", arguments: ["upload": file.metadata])
        guard let result = payload as? [String: Any],
              let id = result["attachmentId"] as? String, !id.isEmpty else {
            throw T3MCPError.invalidResponse("Missing attachment ID.")
        }
        let upload = T3UploadedAttachment(id: id, attachment: file)
        do {
            // Use the signed path on the configured origin, even behind a reverse proxy.
            guard let base = instance.serverBaseURL, let path = result["relativeUrl"] as? String,
                  path.hasPrefix("/api/attachments/upload/"),
                  let url = URL(string: path, relativeTo: base)?.absoluteURL,
                  url.host == base.host, url.path.hasPrefix("/api/attachments/upload/") else {
                throw T3MCPError.invalidResponse("Invalid attachment upload URL.")
            }
            try Task.checkCancellation()
            guard credentials == oauthClient.credentialGeneration(for: instance.id) else { throw CancellationError() }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue(file.mimeType, forHTTPHeaderField: "Content-Type")
            let (_, response) = try await session.upload(for: request, fromFile: file.fileURL, delegate: AttachmentUploadDelegate())
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw T3MCPError.httpError((response as? HTTPURLResponse)?.statusCode ?? 0, file.name)
            }
            return upload
        } catch {
            await discardUploads([upload])
            throw error
        }
    }

    public func discardUploads(_ uploads: [T3UploadedAttachment]) async {
        for upload in uploads {
            _ = try? await callToolRaw(name: "t3_attachment_discard", arguments: ["attachmentId": upload.id])
        }
    }

    public func startTask(
        title: String,
        message: String,
        projectId: String? = nil,
        scratch: Bool = false,
        useWorktree: Bool = false,
        runtimeMode: T3RuntimeMode? = nil,
        modelSelection: T3ModelSelection? = nil,
        generateTitle: Bool = true
    ) async throws -> T3LaunchedThread {
        try await launch(title: title, message: message, projectId: projectId, useWorktree: useWorktree,
                         runtimeMode: runtimeMode, modelSelection: modelSelection, generateTitle: generateTitle,
                         clientRequestId: UUID().uuidString)
    }

    public func launch(
        title: String, message: String, projectId: String?, useWorktree: Bool = false, runtimeMode: T3RuntimeMode?,
        modelSelection: T3ModelSelection?, generateTitle: Bool, clientRequestId: String, attachments: [T3UploadedAttachment] = []
    ) async throws -> T3LaunchedThread {
        var args: [String: Any] = [
            "title": title,
            "clientRequestId": clientRequestId,
            "generateTitle": generateTitle,
            "message": message,
            "runtimeMode": (runtimeMode ?? instance.defaultRuntimeMode).rawValue,
            "interactionMode": "default"
        ]

        if !attachments.isEmpty {
            args["attachments"] = attachments.map(\.descriptor)
            if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args["message"] = nil }
        }
        if let modelSelection {
            args["modelSelection"] = modelSelection.toMCPDictionary()
        }

        if let projectId, !projectId.isEmpty {
            args["projectId"] = projectId
            if useWorktree {
                args["workspaceStrategy"] = [
                    "type": "worktree",
                    "startFromOrigin": true
                ]
            }
        } else {
            args["scratch"] = true
        }

        let payload = try await callToolRaw(name: "t3_thread_launch", arguments: args)
        let dict = payload as? [String: Any]
        let threadMeta = dict?["thread"] as? [String: Any]
        let threadId = (dict?["threadId"] as? String)
            ?? (dict?["id"] as? String)
            ?? (threadMeta?["threadId"] as? String)
            ?? (threadMeta?["id"] as? String)
        let returnedTitle = (dict?["title"] as? String)
            ?? (threadMeta?["title"] as? String)
            ?? title
        let status = (dict?["status"] as? String)
            ?? (threadMeta?["status"] as? String)
            ?? "starting"
        let returnedProjectId = (dict?["projectId"] as? String)
            ?? (threadMeta?["projectId"] as? String)
        let (settled, settledAt) = Self.parseState("settled", primary: threadMeta, fallback: dict)
        let (archived, _) = Self.parseState("archived", primary: threadMeta, fallback: dict)
        let summary = Self.stringifyPayload(payload)
        guard let threadId, !threadId.isEmpty else { throw T3MCPError.invalidResponse("Launch was not confirmed.") }
        return T3LaunchedThread(threadId: threadId, title: returnedTitle, status: status,
                                rawSummary: summary, runId: dict?["runId"] as? String,
                                projectId: returnedProjectId, settled: settled,
                                settledAt: settledAt, archived: archived)
    }

    public func sendToThread(threadId: String, message: String, mode: String = "auto") async throws -> String {
        try await sendToThread(threadId: threadId, message: message, mode: mode, clientRequestId: UUID().uuidString)
    }

    public func sendToThread(threadId: String, message: String, mode: String = "auto", clientRequestId: String,
                             attachments: [T3UploadedAttachment] = []) async throws -> String {
        var args: [String: Any] = ["threadId": threadId, "message": message, "clientRequestId": clientRequestId]
        if attachments.isEmpty {
            args["mode"] = mode
        } else {
            args["attachments"] = attachments.map(\.descriptor)
            if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args["message"] = nil }
        }
        let payload = try await callToolRaw(
            name: attachments.isEmpty ? "t3_thread_send" : "t3_thread_send_attachments", arguments: args
        )
        return Self.stringifyPayload(payload)
    }

    public static func runId(from receipt: String) -> String? {
        let object = try? JSONSerialization.jsonObject(with: Data(receipt.utf8)) as? [String: Any]
        return object?["runId"] as? String
    }

    public func organizeThread(threadId: String, action: T3ThreadOrganizeAction) async throws -> String {
        let receipt = try await organizeThreadConfirmed(threadId: threadId, action: action)
        return receipt.rawSummary
    }

    public func organizeThreadConfirmed(
        threadId: String,
        action: T3ThreadOrganizeAction,
        verifyingProjectId: String? = nil
    ) async throws -> T3ThreadOrganizeReceipt {
        let payload = try await callToolRaw(
            name: "t3_thread_organize",
            arguments: [
                "threadId": threadId,
                "action": action.rawValue
            ]
        )
        return try Self.parseOrganizeReceipt(
            payload,
            expectedThreadId: threadId,
            action: action,
            verifyingProjectId: verifyingProjectId
        )
    }

    public static func parseOrganizeReceipt(
        _ payload: Any,
        expectedThreadId: String,
        action: T3ThreadOrganizeAction,
        verifyingProjectId: String? = nil
    ) throws -> T3ThreadOrganizeReceipt {
        let rawSummary = stringifyPayload(payload)
        guard let dict = payload as? [String: Any] else {
            throw T3MCPError.invalidResponse("Missing conversation action confirmation.")
        }
        let acknowledgments = ["ok", "applied", "success"].compactMap { dict[$0] }
        if acknowledgments.contains(where: { strictBool($0) != true }) ||
            (dict["error"] != nil && !(dict["error"] is NSNull)) {
            let message = nonEmptyString(dict["message"]) ?? nonEmptyString(dict["error"]) ?? "The conversation action was rejected."
            throw T3MCPError.toolError(message)
        }
        if let echoedAction = dict["action"], echoedAction as? String != action.rawValue {
            throw T3MCPError.invalidResponse("Unexpected conversation action.")
        }

        let threadMeta = dict["thread"] as? [String: Any]
        let echoedIDs = [threadMeta?["threadId"], threadMeta?["id"], dict["threadId"], dict["id"]].compactMap { $0 }
        guard echoedIDs.allSatisfy({ $0 as? String == expectedThreadId }) else {
            throw T3MCPError.invalidResponse("Unexpected conversation in organization response.")
        }

        let echoedProjects = [threadMeta?["projectId"], dict["projectId"]].compactMap { $0 }
        var resolvedProjectId: String?
        for rawProject in echoedProjects {
            guard let project = rawProject as? String, !project.isEmpty else {
                throw T3MCPError.invalidResponse("Could not verify the conversation’s workspace.")
            }
            if let existing = resolvedProjectId, existing != project {
                throw T3MCPError.invalidResponse("Could not verify the conversation’s workspace.")
            }
            if let verifyingProjectId, project != verifyingProjectId {
                throw T3MCPError.invalidResponse("Could not verify the conversation’s workspace.")
            }
            resolvedProjectId = project
        }

        let (settled, settledAt) = parseState("settled", primary: threadMeta, fallback: dict)
        let (archived, archivedAt) = parseState("archived", primary: threadMeta, fallback: dict)
        let updatedAt = nonEmptyString(threadMeta?["updatedAt"]) ?? nonEmptyString(dict["updatedAt"])

        // Older hosts acknowledge the operation with a sequence number or the
        // target thread ID. Reject empty, unrelated, or contradictory responses.
        let sequence = dict["sequence"].flatMap(strictInt)
        guard !echoedIDs.isEmpty || !acknowledgments.isEmpty || (sequence ?? -1) >= 0 else {
            throw T3MCPError.invalidResponse("Missing conversation action confirmation.")
        }
        let key: String
        let actual: Bool?
        let expected: Bool
        switch action {
        case .settle, .unsettle, .markUnread:
            (key, actual, expected) = ("settled", settled, action == .settle)
        case .archive, .unarchive:
            (key, actual, expected) = ("archived", archived, action == .archive)
        case .pin, .unpin:
            let pinned = (threadMeta?["pinned"] ?? dict["pinned"]).flatMap(strictBool)
            (key, actual, expected) = ("pinned", pinned, action == .pin)
        }
        let supplied = [threadMeta?[key], dict[key], threadMeta?[key + "At"], dict[key + "At"]]
            .compactMap { $0 }.contains { !($0 is NSNull) }
        if supplied && actual != expected {
            throw T3MCPError.invalidResponse("The server did not confirm the requested conversation state.")
        }

        return T3ThreadOrganizeReceipt(
            threadId: expectedThreadId,
            projectId: resolvedProjectId ?? verifyingProjectId,
            action: action,
            settled: settled,
            settledAt: settledAt,
            archived: archived,
            archivedAt: archivedAt,
            updatedAt: updatedAt,
            rawSummary: rawSummary
        )
    }

    public func fetchCapabilities() async throws -> [T3ProviderCapability] {
        let payload = try await callToolRaw(name: "orchestrator_capabilities", arguments: [:])
        return Self.parseProviderCapabilities(payload)
    }

    public func configureThread(threadId: String, modelSelection: T3ModelSelection) async throws -> String {
        let payload = try await callToolRaw(
            name: "t3_thread_configure",
            arguments: [
                "threadId": threadId,
                "modelSelection": modelSelection.toMCPDictionary()
            ]
        )
        return Self.stringifyPayload(payload)
    }

    public func listScheduledTasks(projectId: String? = nil) async throws -> [T3ScheduledRoutine] {
        try await fetchScheduledTasks(projectId: projectId, detailID: nil)
    }

    private func fetchScheduledTasks(projectId: String?, detailID: String?) async throws -> [T3ScheduledRoutine] {
        guard projectId?.trimmingCharacters(in: .whitespacesAndNewlines) != "",
              detailID?.trimmingCharacters(in: .whitespacesAndNewlines) != "" else {
            throw T3MCPError.invalidResponse("Missing workspace or routine ID.")
        }
        var args: [String: Any] = [:]
        if let projectId { args["projectId"] = projectId }
        if let detailID { args["scheduledTaskId"] = detailID }
        let payload = try await callToolRaw(name: "list_scheduled_tasks", arguments: args)
        return try Self.parseScheduledRoutines(payload, projectId: projectId, detailID: detailID)
    }

    public func scheduledTask(id: String, projectId: String?) async throws -> T3ScheduledRoutine {
        guard let task = try await fetchScheduledTasks(projectId: projectId, detailID: id).first,
              let prompt = task.prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw T3MCPError.invalidResponse("The server did not return this routine’s prompt.")
        }
        return task
    }

    @discardableResult
    public func runScheduledTaskNow(scheduledTaskId: String) async throws -> T3ScheduledRunReceipt {
        guard !scheduledTaskId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw T3MCPError.invalidResponse("Missing routine ID.")
        }
        let payload = try await callToolRaw(name: "run_scheduled_task_now", arguments: ["taskId": scheduledTaskId])
        guard let receipt = payload as? [String: Any], receipt["taskId"] as? String == scheduledTaskId else {
            throw T3MCPError.invalidResponse("Could not verify which routine started.")
        }
        guard let threadId = receipt["threadId"] as? String,
              !threadId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if let reason = receipt["lastRunError"] as? String, !reason.isEmpty {
                throw T3MCPError.toolError(reason)
            }
            throw T3MCPError.invalidResponse("The scheduler did not confirm a start.")
        }
        return T3ScheduledRunReceipt(taskId: scheduledTaskId, threadId: threadId)
    }

    public func upsertScheduledTask(
        scheduledTaskId: String? = nil,
        projectId: String? = nil,
        title: String? = nil,
        prompt: String? = nil,
        schedule: T3RoutineSchedule? = nil,
        enabled: Bool? = nil
    ) async throws -> String {
        var args: [String: Any] = [:]
        if let scheduledTaskId, !scheduledTaskId.isEmpty { args["scheduledTaskId"] = scheduledTaskId }
        if let projectId, !projectId.isEmpty { args["projectId"] = projectId }
        if let title, !title.isEmpty { args["title"] = title }
        if let prompt, !prompt.isEmpty { args["prompt"] = prompt }
        if let schedule {
            guard schedule.type != .unknown else { throw T3MCPError.invalidResponse("Unknown routine trigger.") }
            args["schedule"] = schedule.toDictionary()
        }
        if let enabled { args["enabled"] = enabled }
        if scheduledTaskId == nil {
            args["bindToCurrentThread"] = false
            args["freshSession"] = true
        }
        let payload = try await callToolRaw(name: "schedule_task", arguments: args)
        return Self.stringifyPayload(payload)
    }

    public func deleteScheduledTask(scheduledTaskId: String) async throws -> String {
        let payload = try await callToolRaw(
            name: "delete_scheduled_task",
            arguments: ["scheduledTaskId": scheduledTaskId]
        )
        return Self.stringifyPayload(payload)
    }

    // MARK: - Low-level JSON-RPC over Streamable HTTP

    func sendRPC(
        method: String,
        params: [String: Any]?,
        expectResponse: Bool,
        allowUnauthorizedRetry: Bool = true
    ) async throws -> Any {
        try await performRPC(
            method: method,
            params: params,
            expectResponse: expectResponse,
            canRetryUnauthorized: allowUnauthorizedRetry && instance.authMode == .oauth,
            hasRefreshedAfterUnauthorized: false,
            overrideToken: nil
        )
    }

    private func performRPC(
        method: String,
        params: [String: Any]?,
        expectResponse: Bool,
        canRetryUnauthorized: Bool,
        hasRefreshedAfterUnauthorized: Bool,
        overrideToken: String?
    ) async throws -> Any {
        guard let url = instance.mcpURL else {
            throw T3MCPError.invalidURL
        }

        // A retained client or an expired MCP session may outlive account replacement.
        guard credentials == oauthClient.credentialGeneration(for: instance.id) else { throw CancellationError() }
        let token: String
        if let overrideToken {
            token = overrideToken
        } else {
            token = try await oauthClient.validAccessToken(for: instance)
        }
        guard credentials == oauthClient.credentialGeneration(for: instance.id) else { throw CancellationError() }
        var body: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method
        ]
        if expectResponse {
            let id = nextRequestId
            nextRequestId += 1
            body["id"] = id
        }
        if let params {
            body["params"] = params
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let mcpSessionId {
            request.setValue(mcpSessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let startedAt = ContinuousClock.now
        let (data, response) = try await session.data(for: request)
        let elapsedMs = Int((startedAt.duration(to: .now).components.seconds * 1000)
            + (startedAt.duration(to: .now).components.attoseconds / 1_000_000_000_000_000))
        let host = url.host ?? "unknown"
        guard credentials == oauthClient.credentialGeneration(for: instance.id) else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else {
            Log.mcp.error("Non-HTTP MCP response host=\(host, privacy: .private) method=\(method, privacy: .public)")
            throw T3MCPError.invalidResponse("Non-HTTP response")
        }

        if let newSessionId = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !newSessionId.isEmpty {
            mcpSessionId = newSessionId
        }

        if http.statusCode == 401 {
            Log.mcp.warning("MCP HTTP 401 host=\(host, privacy: .private) method=\(method, privacy: .public) durationMs=\(elapsedMs, privacy: .public)")
            if instance.authMode == .oauth {
                if canRetryUnauthorized {
                    let refreshedToken = try await oauthClient.validAccessToken(
                        for: instance,
                        forceRefresh: true,
                        failingAccessToken: token
                    )
                    guard credentials == oauthClient.credentialGeneration(for: instance.id) else {
                        throw CancellationError()
                    }
                    return try await performRPC(
                        method: method,
                        params: params,
                        expectResponse: expectResponse,
                        canRetryUnauthorized: false,
                        hasRefreshedAfterUnauthorized: true,
                        overrideToken: refreshedToken
                    )
                }
                if hasRefreshedAfterUnauthorized {
                    oauthClient.markSignedOut(for: instance.id, expectedGeneration: credentials)
                    throw T3OAuthError.sessionExpired
                }
            }
            throw T3MCPError.unauthorized
        }

        guard (200..<300).contains(http.statusCode) else {
            Log.mcp.error("MCP HTTP error host=\(host, privacy: .private) method=\(method, privacy: .public) status=\(http.statusCode, privacy: .public) durationMs=\(elapsedMs, privacy: .public)")
            let text = String(data: data, encoding: .utf8) ?? ""
            throw T3MCPError.httpError(http.statusCode, text)
        }

        Log.mcp.debug("MCP RPC ok host=\(host, privacy: .private) method=\(method, privacy: .public) status=\(http.statusCode, privacy: .public) durationMs=\(elapsedMs, privacy: .public)")

        if !expectResponse { return [:] as [String: Any] }
        guard !data.isEmpty, http.statusCode != 202 else {
            throw T3MCPError.invalidResponse("No confirmation from the server.")
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let jsonObject = try Self.parseJSONRPCEnvelope(data: data, contentType: contentType, expectedID: body["id"] as? Int)

        if let errorObj = jsonObject["error"] as? [String: Any] {
            let code = errorObj["code"] as? Int ?? -1
            let message = errorObj["message"] as? String ?? "Unknown RPC error"
            Log.mcp.error("MCP JSON-RPC error host=\(host, privacy: .private) method=\(method, privacy: .public) code=\(code, privacy: .public)")
            throw T3MCPError.rpcError(code, message)
        }
        guard let result = jsonObject["result"] else {
            throw T3MCPError.invalidResponse("Missing 'result' in JSON-RPC response")
        }
        return result
    }

    public static func parseJSONRPCEnvelope(data: Data, contentType: String, expectedID: Int? = nil) throws -> [String: Any] {
        if contentType.contains("text/event-stream") {
            let text = String(data: data, encoding: .utf8) ?? ""
            let events = text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n\n")
            for event in events {
                let dataLines = event
                    .components(separatedBy: .newlines)
                    .filter { $0.hasPrefix("data:") }
                    .map { line -> String in
                        let stripped = String(line.dropFirst(5))
                        return stripped.hasPrefix(" ") ? String(stripped.dropFirst()) : stripped
                    }
                guard !dataLines.isEmpty else { continue }
                let joined = dataLines.joined(separator: "\n")
                if let eventData = joined.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any] {
                    if let expectedID, parsed["id"] as? Int != expectedID { continue }
                    if parsed["result"] != nil || parsed["error"] != nil {
                        return parsed
                    }
                }
            }
            throw T3MCPError.invalidResponse("No JSON-RPC payload found in SSE stream")
        }

        guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw T3MCPError.invalidResponse("Response was not a JSON object")
        }
        if let expectedID, parsed["id"] as? Int != expectedID {
            throw T3MCPError.invalidResponse("Unexpected RPC response ID.")
        }
        return parsed
    }

    public static func extractToolPayload(from result: Any) throws -> Any {
        guard let dict = result as? [String: Any] else { return result }
        let isError = (dict["isError"] as? Bool) ?? false

        if let structured = dict["structuredContent"] {
            if isError {
                let message = (structured as? [String: Any])?["message"] as? String
                throw T3MCPError.toolError(message ?? stringifyPayload(structured))
            }
            return structured
        }

        let content = (dict["content"] as? [[String: Any]]) ?? []
        let textParts = content.compactMap { item -> String? in
            guard (item["type"] as? String) == "text" else { return nil }
            return item["text"] as? String
        }
        let combined = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        if isError {
            throw T3MCPError.toolError(combined.isEmpty ? "Unknown T3 tool error" : combined)
        }
        if combined.isEmpty {
            return [:] as [String: Any]
        }
        if let jsonData = combined.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: jsonData) {
            return parsed
        }
        return combined
    }

    public static func parseLaunchLookupResult(
        _ payload: Any,
        expectedProjectId: String,
        expectedClientRequestId: String
    ) throws -> T3LaunchLookupResult {
        let rawList: [[String: Any]]
        if let arr = payload as? [[String: Any]] {
            rawList = arr
        } else if let dict = payload as? [String: Any],
                  let rows = (dict["threads"] as? [[String: Any]])
                    ?? (dict["items"] as? [[String: Any]])
                    ?? (dict["matches"] as? [[String: Any]])
                    ?? (dict["results"] as? [[String: Any]]) {
            rawList = rows
        } else {
            throw T3MCPError.invalidResponse("Could not verify the launch lookup response.")
        }

        // A single visible row on a partial page cannot establish uniqueness.
        if let envelope = payload as? [String: Any] {
            if let project = envelope["projectId"], project as? String != expectedProjectId {
                throw T3MCPError.invalidResponse("Unexpected workspace in launch lookup.")
            }
            if let total = envelope["total"], strictInt(total) != rawList.count {
                throw T3MCPError.invalidResponse("Incomplete launch lookup.")
            }
            if let next = envelope["nextCursor"], !(next is NSNull) {
                throw T3MCPError.invalidResponse("Incomplete launch lookup.")
            }
        }
        guard let row = rawList.first else { return .notFound }
        guard rawList.count == 1 else { return .ambiguous(count: rawList.count) }
        // T3 filters by request ID on the server and may omit it in the returned summary.
        if let echoed = row["clientRequestId"], echoed as? String != expectedClientRequestId {
            return .notFound
        }
        guard let match = parseThreadList(rawList).first,
              match.projectId == expectedProjectId,
              match.id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              row["threadId"] == nil || row["threadId"] as? String == match.id else {
            throw T3MCPError.invalidResponse("Could not verify the conversation in launch lookup.")
        }
        return .matched(match)
    }

    static func parseThreadList(_ payload: Any) -> [T3ThreadSummary] {
        let rawList: [[String: Any]]
        if let arr = payload as? [[String: Any]] {
            rawList = arr
        } else if let dict = payload as? [String: Any] {
            rawList = (dict["threads"] as? [[String: Any]])
                ?? (dict["items"] as? [[String: Any]])
                ?? (dict["matches"] as? [[String: Any]])
                ?? (dict["results"] as? [[String: Any]])
                ?? []
        } else {
            rawList = []
        }

        return rawList.compactMap { item in
            let id = (item["id"] as? String) ?? (item["threadId"] as? String) ?? ""
            guard !id.isEmpty else { return nil }
            let title = (item["title"] as? String) ?? id
            let (settled, settledAt) = Self.parseState("settled", primary: item)
            let (archived, archivedAt) = Self.parseState("archived", primary: item)
            let (snoozed, snoozedUntil) = Self.parseSnoozeState(primary: item)
            return T3ThreadSummary(
                id: id,
                title: title,
                status: item["status"] as? String,
                projectId: item["projectId"] as? String,
                updatedAt: Self.nonEmptyString(item["updatedAt"]),
                branch: Self.nonEmptyString(item["branch"]),
                settled: settled,
                settledAt: settledAt,
                archived: archived,
                archivedAt: archivedAt,
                snoozed: snoozed,
                snoozedUntil: snoozedUntil,
                pinned: item["pinned"].flatMap(Self.strictBool) ?? false,
                itemCount: item["itemCount"].flatMap(Self.strictInt),
                latestRunId: item["latestRunId"] as? String,
                pendingRequestCount: item["pendingRequestCount"].flatMap(Self.strictInt),
                waitingForInput: item["waitingForInput"].flatMap(Self.strictBool)
            )
        }
    }

    public static func parseScheduledRoutineList(_ payload: Any, projectId: String?) throws -> [T3ScheduledRoutine] {
        try parseScheduledRoutines(payload, projectId: projectId, detailID: nil)
    }

    private static func parseScheduledRoutines(
        _ payload: Any, projectId: String?, detailID: String?
    ) throws -> [T3ScheduledRoutine] {
        let envelope = payload as? [String: Any]
        guard let items = envelope?["tasks"] as? [[String: Any]], detailID == nil || items.count == 1 else {
            throw T3MCPError.invalidResponse("Expected a list of routines.")
        }

        let decoder = JSONDecoder()
        var ids = Set<String>()
        var workspace = projectId
        return try items.map { item in
            guard let id = item["scheduledTaskId"] as? String,
                  !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ids.insert(id).inserted, detailID == nil || id == detailID else {
                throw T3MCPError.invalidResponse("Missing, duplicate or unexpected routine ID.")
            }
            guard let project = item["projectId"] as? String,
                  !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  workspace == nil || project == workspace else {
                throw T3MCPError.invalidResponse("Could not verify the routine’s workspace.")
            }
            workspace = project
            var fields = item
            fields["id"] = id
            if detailID == nil { fields.removeValue(forKey: "prompt") }
            let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            fields["title"] = title?.isEmpty == false ? title : "Routine"
            guard item["schedule"] == nil || item["schedule"] is NSNull || item["schedule"] is [String: Any] else {
                throw T3MCPError.invalidResponse("Invalid routine trigger.")
            }
            var trigger = item["schedule"] as? [String: Any] ?? [:]
            if trigger["type"] == nil || trigger["type"] is NSNull { trigger["type"] = "unknown" }
            if trigger["timeZone"] == nil { trigger["timeZone"] = item["timeZone"] }
            fields["schedule"] = trigger
            do {
                let data = try JSONSerialization.data(withJSONObject: fields)
                return try decoder.decode(T3ScheduledRoutine.self, from: data)
            } catch {
                throw T3MCPError.invalidResponse("Invalid routine metadata.")
            }
        }
    }

    public static func parseProviderCapabilities(_ payload: Any) -> [T3ProviderCapability] {
        guard let dict = payload as? [String: Any],
              let rawProviders = dict["providers"] as? [[String: Any]] else {
            return []
        }

        let effortOptionIds = Set(["reasoningEffort", "thought_level", "effort"])

        return rawProviders.compactMap { prov in
            let constraints = (prov["constraints"] as? [String]) ?? []
            let isDisabled = constraints.contains(where: { $0.localizedCaseInsensitiveContains("disabled") })
            guard !isDisabled else { return nil }

            let instanceId = (prov["providerInstanceId"] as? String) ?? ""
            let driverKind = (prov["driverKind"] as? String) ?? instanceId
            let displayName = (prov["displayName"] as? String) ?? instanceId
            let rawModels = (prov["models"] as? [[String: Any]]) ?? []
            guard !instanceId.isEmpty, !rawModels.isEmpty else { return nil }

            let models: [T3ModelCapability] = rawModels.compactMap { m in
                guard let id = m["id"] as? String, !id.isEmpty else { return nil }
                let label = (m["label"] as? String) ?? id
                let favorite = (m["favorite"] as? Bool) ?? false

                var effort: T3EffortOption? = nil
                if let rawOpts = m["options"] as? [[String: Any]] {
                    for opt in rawOpts {
                        guard let optId = opt["id"] as? String, effortOptionIds.contains(optId) else { continue }
                        let values = (opt["values"] as? [String]) ?? []
                        guard !values.isEmpty else { continue }
                        effort = T3EffortOption(
                            optionId: optId,
                            values: values,
                            defaultValue: opt["default"] as? String
                        )
                        break
                    }
                }

                return T3ModelCapability(id: id, label: label, effortOption: effort, isFavorite: favorite)
            }

            guard !models.isEmpty else { return nil }
            return T3ProviderCapability(
                providerInstanceId: instanceId,
                driverKind: driverKind,
                displayName: displayName,
                models: models
            )
        }
    }

    private static func stringifyPayload(_ payload: Any) -> String {
        if let str = payload as? String { return str }
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return String(describing: payload)
    }
}
