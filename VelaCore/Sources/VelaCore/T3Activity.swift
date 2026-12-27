import Foundation

public struct T3RunActivity: Equatable, Sendable {
    public enum Coverage: Equatable, Sendable { case unavailable, partial, complete }

    public let threadId: String
    public let projectId: String
    public let runId: String
    public private(set) var items: [T3ActivityItem]
    public let coverage: Coverage
    public let runStatus: String?
    public let activeRunId: String?
    public let latestRunId: String?
    public let pendingQuestionRequestIds: [String]
    public let pendingRequestCount: Int?
    public let pendingWorkCount: Int?
    public let link: URL?
    public let runtimeMode: T3RuntimeMode?

    public mutating func clearStepPreviews() {
        for index in items.indices { items[index].preview = nil }
    }

    public var pendingApprovals: [T3ActivityItem] {
        guard activeRunId == runId, (pendingRequestCount ?? 0) > pendingQuestionRequestIds.count else { return [] }
        return items.filter { $0.isPendingApproval && $0.sourceThreadId == threadId }
    }

    public init(threadId: String, projectId: String, runId: String, items: [T3ActivityItem] = [],
                coverage: Coverage, runStatus: String? = nil, activeRunId: String? = nil,
                latestRunId: String? = nil, pendingQuestionRequestIds: [String] = [],
                pendingRequestCount: Int? = nil, pendingWorkCount: Int? = nil, link: URL? = nil,
                runtimeMode: T3RuntimeMode? = nil) {
        self.threadId = threadId
        self.projectId = projectId
        self.runId = runId
        self.items = items
        self.coverage = coverage
        self.runStatus = runStatus
        self.activeRunId = activeRunId
        self.latestRunId = latestRunId
        self.pendingQuestionRequestIds = pendingQuestionRequestIds
        self.pendingRequestCount = pendingRequestCount
        self.pendingWorkCount = pendingWorkCount
        self.link = link
        self.runtimeMode = runtimeMode
    }
}

public struct T3ActivityItem: Identifiable, Equatable, Sendable {
    public let itemId: String
    public let runId: String
    public let sourceThreadId: String
    public let position: Int
    public let type: String
    public let status: String
    public let title: String
    public let evidenceURL: URL?
    public let approvalText: String?
    public fileprivate(set) var preview: T3ActivityPreview?
    public var isPendingApproval: Bool {
        type == "approval_request" && (status == "waiting" || status == "pending")
    }
    public var id: String { "\(sourceThreadId.utf8.count):\(sourceThreadId)\(itemId)" }

    private static let titles = [
        "tool_call": "Tool call", "tool_result": "Tool result", "tool": "Tool",
        "command_execution": "Command", "command": "Command", "file_change": "File operation",
        "mcp_tool_call": "MCP tool call", "web_search": "Web search", "plan": "Plan",
        "reasoning": "Reasoning", "subagent": "Subagent", "background_task": "Background task",
        "approval_request": "Approval request", "question": "Question", "error": "Error",
        "dynamic_tool": "Tool call", "file_search": "File search", "user_input_request": "Question",
        "proposed_plan": "Plan", "todo_list": "Plan", "notification": "Notification",
        "system_notice": "Notification", "checkpoint": "Checkpoint"
    ]

    init(itemId: String, runId: String, sourceThreadId: String, position: Int,
         type: String, status: String, evidenceURL: URL?, approvalText: String? = nil) {
        self.itemId = itemId
        self.runId = runId
        self.sourceThreadId = sourceThreadId
        self.position = position
        self.type = Self.titles[type] == nil ? "unknown" : type
        self.title = Self.titles[type] ?? "Activity"
        self.status = ["idle", "pending", "running", "waiting", "completed", "failed", "cancelled",
                       "interrupted"].contains(status) ? status : "unknown"
        self.evidenceURL = evidenceURL
        self.approvalText = approvalText
    }
}

extension T3MCPClient {
    public func readActivity(threadId: String, projectId: String, runId: String, latestOnly: Bool = false,
                             includePreviews: Bool = false) async throws -> T3RunActivity {
        let reader = ActivityReader(instance: instance, threadId: threadId, projectId: projectId, runId: runId)
        return try await reader.read(latestOnly: latestOnly, includePreviews: includePreviews) { arguments in
            try await self.callToolRaw(name: "t3_thread_read", arguments: arguments)
        }
    }
}

struct ActivityReader {
    typealias Fields = [String: Any]
    static let maxPages = 3
    let instance: T3InstanceConfig
    let threadId: String
    let projectId: String
    let runId: String

    func valid(_ id: String) -> Bool {
        !id.isEmpty && id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    func verifiedPage(_ payload: Any) throws -> (Fields, Fields) {
        guard let page = payload as? Fields, let scope = page["thread"] as? Fields,
              scope["threadId"] as? String == threadId, scope["projectId"] as? String == projectId else {
            throw T3MCPError.invalidResponse("Could not verify the activity thread.")
        }
        return (page, scope)
    }

    private func trustedLink(_ value: Any?, collection: String, target: String) -> URL? {
        guard var raw = value as? String else { return nil }
        // T3 includes its native thread deep link in a Markdown label.
        if raw.hasPrefix("["), raw.hasSuffix(")"), let start = raw.range(of: "](", options: .backwards) {
            raw = String(raw[start.upperBound...].dropLast())
        }
        guard let url = URL(string: raw), url.user == nil, url.password == nil, url.query == nil,
              url.fragment == nil else { return nil }
        if url.scheme == "t3-thread" {
            let path = url.pathComponents
            guard collection == "threads", url.host == "v2", url.port == nil,
                  path.count == 3, UUID(uuidString: path[1]) != nil, path[2] == target else { return nil }
            return url
        }
        // External MCP clients receive hosted links, even for a self-hosted server.
        if url.host?.lowercased() == "app.t3.codes" {
            let path = url.pathComponents
            guard collection == "threads", url.scheme == "https", url.port == nil,
                  path.count == 4, path[1] == "threads", UUID(uuidString: path[2]) != nil,
                  path[3] == target, target != ".", target != "..", !target.contains("/") else { return nil }
            return url
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              instance.hasSameOrigin(as: .init(name: "", baseURLString: raw)),
              url.pathComponents.contains(target) else { return nil }
        return url
    }

    private func unsupported(_ message: String) -> Bool {
        let text = message.lowercased()
        return (text.contains("activity") || text.contains("view")) &&
            ["unsupported", "not supported", "does not support", "only messages", "messages only", "expected 'messages'", "expected \"messages\""]
                .contains(where: text.contains)
    }

    func read(isolation: isolated (any Actor)? = #isolation, latestOnly: Bool = false,
              includePreviews: Bool = false, fetch: (Fields) async throws -> Any) async throws -> T3RunActivity {
        guard [projectId, threadId, runId].allSatisfy(valid) else {
            throw T3MCPError.invalidResponse("Invalid activity scope.")
        }
        let showPreviews = includePreviews && !latestOnly
        var thread: Fields = [:]
        var status: String?
        var items: [String: T3ActivityItem] = [:]
        var before: Int?
        var sawActivity = false
        var explicitActivity = false
        var gaps = false
        var coverage = T3RunActivity.Coverage.partial

        // Read newest first, capped to recent pages.
        for _ in 0..<(latestOnly ? 1 : Self.maxPages) {
            try Task.checkCancellation()
            var args: Fields = ["threadId": threadId, "view": "activity", "limit": latestOnly ? 20 : 100,
                                "runLimit": 50, "maxCharsPerItem": before == nil || showPreviews ? 1024 : 64]
            if let before { args["beforePosition"] = before }
            let payload: Any
            do {
                payload = try await fetch(args)
            } catch T3MCPError.toolError(let message) where unsupported(message) {
                coverage = items.isEmpty ? .unavailable : .partial
                break
            } catch T3MCPError.rpcError(-32602, let message) where unsupported(message) {
                coverage = items.isEmpty ? .unavailable : .partial
                break
            } catch let error as URLError where before != nil && error.code != .cancelled {
                break
            } catch T3MCPError.httpError where before != nil {
                break
            }
            let (page, scope) = try verifiedPage(payload)
            if before == nil {
                thread = scope
                let runs = (page["recentRuns"] as? [Fields] ?? []).filter { $0["runId"] as? String == runId }
                if runs.count == 1, let value = runs.first?["status"] as? String,
                   ["preparing", "queued", "starting", "running", "waiting", "completed", "interrupted",
                    "failed", "cancelled", "rolled_back"].contains(value) {
                    status = value
                }
            }
            if page["view"] as? String == "messages" {
                coverage = items.isEmpty ? .unavailable : .partial
                break
            }
            if page["view"] as? String == "activity" { explicitActivity = true }
            guard let rows = page["items"] as? [Any] else { break }
            for raw in rows {
                guard let row = raw as? Fields, let type = row["type"] as? String else {
                    gaps = true
                    continue
                }
                if type == "message" || type.hasSuffix("_message") { continue }
                sawActivity = true
                guard let run = row["runId"] as? String, valid(run) else { gaps = true; continue }
                guard run == runId else { continue }
                let rawKey = (row["itemId"] as? String) ?? (row["id"] as? String)
                guard let key = rawKey, valid(key),
                      let position = row["position"] as? Int, position >= 0 else { gaps = true; continue }
                let source = (row["sourceThreadId"] as? String).flatMap({ valid($0) ? $0 : nil }) ?? threadId
                let itemStatus = row["status"] as? String ?? ""
                // Chat needs the approval prompt even when step previews are disabled.
                var approvalText: String?
                if type == "approval_request", ["waiting", "pending"].contains(itemStatus),
                   row["sourceThreadId"] as? String == threadId, thread["activeRunId"] as? String == runId,
                   let text = (row["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    let truncated = row["textTruncated"] as? Bool == true || row["nextTextOffset"] is Int || text.count > 1024
                    approvalText = String(text.prefix(1024)) + (truncated ? "…" : "")
                }
                var item = T3ActivityItem(itemId: key, runId: run, sourceThreadId: source, position: position,
                                          type: type, status: itemStatus,
                                          evidenceURL: trustedLink(row["link"], collection: "items", target: key),
                                          approvalText: approvalText)
                if items[item.id] == nil {
                    if showPreviews {
                        item.preview = T3ActivityPreview(row: row, item: item)
                    }
                    items[item.id] = item
                }
            }
            // hasMore describes forward pagination on some T3 versions.
            if let cursor = page["earlierPosition"] as? Int {
                guard cursor >= 0, cursor < (before ?? Int.max), !rows.isEmpty else { break }
                before = cursor
                continue
            }
            if !sawActivity && !gaps && !explicitActivity {
                coverage = .unavailable
            } else if !gaps && status != nil && page["hasMore"] as? Bool == false &&
                        (!items.isEmpty || explicitActivity) {
                coverage = .complete
            }
            break
        }
        let active = thread["activeRunId"] as? String
        let latest = thread["latestRunId"] as? String
        // Pending fields describe the thread, never an arbitrary historical run.
        let current = active == runId || (active == nil && latest == runId &&
            (thread["activeRunId"] == nil || thread["activeRunId"] is NSNull))
        let requests = thread["pendingRequestCount"] as? Int
        let questions = (thread["pendingQuestionRequestIds"] as? [String] ?? []).filter(valid)
        let work = T3MCPClient.pendingWork(in: thread)
        return T3RunActivity(threadId: threadId, projectId: projectId, runId: runId,
            items: items.values.sorted { ($0.position, $0.id) < ($1.position, $1.id) },
            coverage: coverage, runStatus: status, activeRunId: active, latestRunId: latest,
            pendingQuestionRequestIds: current ? questions : [],
            pendingRequestCount: current && (requests ?? -1) >= 0 ? requests : nil,
            pendingWorkCount: current ? work : nil,
            link: trustedLink(thread["link"], collection: "threads", target: threadId),
            runtimeMode: (thread["runtimeMode"] as? String).flatMap(T3RuntimeMode.init(rawValue:)))
    }
}
