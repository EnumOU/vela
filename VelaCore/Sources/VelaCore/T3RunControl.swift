import Foundation

public enum T3RunAction: Sendable {
    case interrupt
    case steer(String)
}

public enum T3RunOutcome: Equatable, Sendable {
    case interruptRequested, stopped, queued, steered, answered
    case unsupported, stale, unconfirmed, rejected
}

extension T3MCPClient {
    /// Dispatch a run-control action directly once capabilities are known.
    /// A lost receipt after dispatch is unconfirmed and must not be replayed.
    public func controlRun(
        threadId: String, projectId: String, runId: String, action: T3RunAction, clientRequestId: String
    ) async throws -> T3RunOutcome {
        let tool: String
        var arguments = ["threadId": threadId, "runId": runId, "clientRequestId": clientRequestId]
        switch action {
        case .interrupt:
            tool = "t3_thread_interrupt"
        case .steer(let text):
            tool = "t3_thread_send"
            arguments["mode"] = "steer"
            arguments["message"] = text
        }
        guard (Array(arguments.values) + [projectId]).allSatisfy({
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return .rejected }

        let support = try await runControlSupport()
        switch action {
        case .interrupt where !support.interrupt: return .unsupported
        case .steer where !support.steer: return .unsupported
        default: break
        }

        try Task.checkCancellation()
        do {
            // callTool can replay a mutation on session expiry. Dispatch exactly once instead.
            let result = try await sendRPC(
                method: "tools/call",
                params: ["name": tool, "arguments": arguments],
                expectResponse: true,
                allowUnauthorizedRetry: false
            )
            guard let receipt = try Self.extractToolPayload(from: result) as? [String: Any],
                  receipt["threadId"] as? String == threadId else { return .unconfirmed }
            let status = receipt["status"] as? String
            if case .interrupt = action, status == "no_active_run" { return .stale }
            guard receipt["runId"] as? String == runId else { return .unconfirmed }
            switch action {
            case .interrupt:
                switch status {
                case "interrupt_requested": return .interruptRequested
                case "interrupted", "cancelled": return .stopped
                case "completed", "failed", "rolled_back": return .stale
                default: return .unconfirmed
                }
            case .steer:
                switch receipt["delivery"] as? String {
                case "queued": return .queued
                case "steered": return .steered
                case "rejected": return .rejected
                default: return .unconfirmed
                }
            }
        } catch T3MCPError.toolError(let message) {
            return Self.mapRunControlToolError(message)
        } catch T3MCPError.rpcError(-32601, _) {
            return .unsupported
        } catch T3MCPError.rpcError(-32602, _), T3MCPError.unauthorized, T3OAuthError.sessionExpired {
            return .rejected
        } catch {
            return .unconfirmed
        }
    }

    public func runControlSupport() async throws -> (steer: Bool, interrupt: Bool) {
        if let cached = cachedRunControlSupport { return cached }
        try await ensureInitialized()

        let interruptFields: Set<String> = ["threadId", "runId", "clientRequestId"]
        let steerFields = interruptFields.union(["mode", "message"])
        var interruptSupport: Bool?
        var steerSupport: Bool?

        var params: [String: Any] = [:]
        var cursors = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page: [String: Any]?
            do {
                page = try await sendRPC(method: "tools/list", params: params, expectResponse: true) as? [String: Any]
            } catch T3MCPError.rpcError(-32601, _) {
                let result = (steer: false, interrupt: false)
                cachedRunControlSupport = result
                return result
            }
            guard let tools = page?["tools"] as? [[String: Any]] else { break }
            for tool in tools {
                guard let name = tool["name"] as? String else { continue }
                if name == "t3_thread_interrupt", interruptSupport == nil {
                    interruptSupport = Self.toolSupportsFields(tool, fields: interruptFields)
                } else if name == "t3_thread_send", steerSupport == nil {
                    steerSupport = Self.toolSupportsFields(tool, fields: steerFields)
                }
            }
            if interruptSupport != nil, steerSupport != nil { break }
            guard let cursor = page?["nextCursor"] as? String, !cursor.isEmpty,
                  cursors.insert(cursor).inserted else { break }
            params["cursor"] = cursor
        } while true

        let result = (steer: steerSupport ?? false, interrupt: interruptSupport ?? false)
        cachedRunControlSupport = result
        return result
    }

    private static func toolSupportsFields(_ tool: [String: Any], fields: Set<String>) -> Bool {
        guard let schema = tool["inputSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: Any] else { return false }
        return fields.allSatisfy { field in
            guard let property = properties[field] as? [String: Any],
                  property["type"] as? String == "string" else { return false }
            if field == "mode", let modes = property["enum"] as? [String] {
                return modes.contains("steer")
            }
            return true
        }
    }

    private static func mapRunControlToolError(_ message: String) -> T3RunOutcome {
        let lower = message.lowercased()
        if ["no_active_run", "no active run", "not active", "already completed", "not running", "stale"]
            .contains(where: lower.contains) {
            return .stale
        }
        if ["archived", "read-only", "readonly", "read only", "unsupported", "not supported", "subagent"]
            .contains(where: lower.contains) {
            return .unsupported
        }
        return .rejected
    }
}
