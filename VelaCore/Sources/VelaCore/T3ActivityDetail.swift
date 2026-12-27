import Foundation

/// Fetched only for the open step. Never included in chat history or run summaries.
public struct T3ActivityDetail: Equatable, Sendable {
    public struct Section: Equatable, Sendable {
        public enum Kind: Sendable { case details, command, input, output, queries, results }
        public let kind: Kind
        public let text: String
    }

    public let item: T3ActivityItem
    public let updatedAt: String?
    public let title: String?
    public let sections: [Section]
    public let isTruncated: Bool
}

extension T3MCPClient {
    public func readActivityDetail(for item: T3ActivityItem, in key: T3RunKey) async throws -> T3ActivityDetail {
        guard instance.id == key.serverID else { throw T3MCPError.invalidResponse("Unexpected server.") }
        let reader = ActivityReader(instance: instance, threadId: key.threadId, projectId: key.projectId, runId: key.runId)
        return try await reader.detail(for: item) { arguments in
            try await self.callToolRaw(name: "t3_thread_read", arguments: arguments)
        }
    }
}

extension ActivityReader {
    func detail(for item: T3ActivityItem, isolation: isolated (any Actor)? = #isolation,
                fetch: (Fields) async throws -> Any) async throws -> T3ActivityDetail {
        guard item.runId == runId, [projectId, threadId, runId, item.itemId, item.sourceThreadId].allSatisfy(valid) else {
            throw T3MCPError.invalidResponse("Invalid activity scope.")
        }
        var first: Fields = [:]
        var current = item
        var text = "", input = "", output = ""
        var offset = 0
        var truncated = false
        // Bound both the number of reads and the amount of text laid out on the phone.
        for _ in 0..<Self.maxPages {
            try Task.checkCancellation()
            let args: Fields = ["threadId": threadId, "view": "activity", "itemId": item.itemId,
                                "textOffset": offset, "maxCharsPerItem": 20_000]
            let (page, _) = try verifiedPage(await fetch(args))
            guard page["view"] as? String != "messages",
                  let rows = page["items"] as? [Fields], rows.count == 1, let row = rows.first,
                  (row["itemId"] ?? row["id"]) as? String == item.itemId,
                  row["runId"] as? String == runId,
                  (row["sourceThreadId"] ?? threadId) as? String == item.sourceThreadId,
                  row["position"] as? Int == item.position,
                  let type = row["type"] as? String, type != "message", !type.hasSuffix("_message") else {
                throw T3MCPError.invalidResponse("Could not verify the selected step.")
            }
            if offset == 0 {
                first = row
                current = T3ActivityItem(itemId: item.itemId, runId: runId, sourceThreadId: item.sourceThreadId,
                                         position: item.position, type: type, status: row["status"] as? String ?? item.status,
                                         evidenceURL: item.evidenceURL)
                guard current.type == item.type else { throw T3MCPError.invalidResponse("Unexpected step type.") }
            } else {
                guard type == first["type"] as? String else {
                    throw T3MCPError.invalidResponse("Unexpected step type.")
                }
                // A running step changed while paging. Don't combine two versions.
                if row["updatedAt"] as? String != first["updatedAt"] as? String { break }
            }
            let next = row["nextTextOffset"] as? Int
            if offset > 0, let next, next <= offset { break }
            text += row["text"] as? String ?? ""
            input += row["commandInput"] as? String ?? ""
            output += row["commandOutput"] as? String ?? ""
            truncated = next != nil || row["textTruncated"] as? Bool == true
            guard let next, next > offset else { break }
            offset = next
        }
        let title = (first["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sections = detailSections(type: item.type, text: text, description: first["commandDescription"] as? String,
                                      input: input, output: output)
        let showTitle = title.map { value in
            !value.isEmpty && value != item.title && !sections.contains { $0.text == value }
        } ?? false
        return T3ActivityDetail(item: current, updatedAt: first["updatedAt"] as? String,
                                title: showTitle ? title : nil, sections: sections,
                                isTruncated: truncated || first["commandDescriptionTruncated"] as? Bool == true)
    }

    private func detailSections(type: String, text: String, description: String?,
                                input: String, output: String) -> [T3ActivityDetail.Section] {
        var sections: [T3ActivityDetail.Section] = []
        func add(_ kind: T3ActivityDetail.Section.Kind, _ value: String?) {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            sections.append(.init(kind: kind, text: value))
        }

        if type == "command_execution" || type == "command" {
            add(.details, description)
            if input.isEmpty && output.isEmpty {
                add(.command, text)
            } else {
                add(.command, input)
                add(.output, output)
            }
            return sections
        }
        if ["web_search", "file_search", "dynamic_tool"].contains(type),
           let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Fields {
            if type == "dynamic_tool" {
                add(.details, fields["toolName"] as? String)
                add(.input, formatted(fields["input"]))
                add(.output, formatted(fields["output"]))
            } else {
                add(.queries, (fields["patterns"] as? [String])?.joined(separator: "\n") ?? fields["pattern"] as? String)
                if let results = fields["results"] as? [Fields] {
                    let entries = results.compactMap { result -> String? in
                        var lines = ["title", "url", "snippet"].compactMap { result[$0] as? String }
                        if let file = result["fileName"] as? String {
                            let location = ["line", "column"].compactMap { result[$0] as? Int }.map(String.init)
                            lines.append(([file] + location).joined(separator: ":"))
                            if let preview = result["preview"] as? String { lines.append(preview) }
                        }
                        return lines.isEmpty ? formatted(result) : lines.joined(separator: "\n")
                    }
                    add(.results, entries.joined(separator: "\n\n"))
                } else {
                    add(.results, formatted(fields["results"]))
                }
            }
            if !sections.isEmpty || fields.isEmpty { return sections }
        }
        add(.details, text)
        return sections
    }

    private func formatted(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String { return string }
        guard let data = try? JSONSerialization.data(withJSONObject: value,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
