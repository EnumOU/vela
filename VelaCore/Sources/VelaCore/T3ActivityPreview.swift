import Foundation

/// A short label for an open Activity sheet. Never retain the payload, output or raw command.
public struct T3ActivityPreview: Equatable, Sendable {
    public let summary: String?
    public let toolName: String?
    public let updatedAt: String?

    private typealias Fields = [String: Any]

    init(row: [String: Any], item: T3ActivityItem) {
        updatedAt = row["updatedAt"] as? String
        let text = row["text"] as? String ?? ""
        let title = Self.line(row["title"])
        let label = title?.caseInsensitiveCompare(item.title) == .orderedSame ? nil : title
        switch item.type {
        case "command_execution", "command":
            let input = row["commandInput"] as? String ?? (text.hasPrefix("$ ") ? String(text.dropFirst(2)) : "")
            let command = Self.command(input)
            toolName = command.name
            summary = Self.line(row["commandDescription"]) ?? command.action
        case "web_search", "file_search":
            let fields = Self.fields(text)
            let patterns = fields["patterns"] as? [String]
            summary = Self.line(patterns?.joined(separator: " · ")) ?? Self.line(fields["pattern"])
                ?? Self.line(fields["query"]) ?? label
            toolName = item.type
        case "tool_call", "dynamic_tool", "mcp_tool_call", "tool", "tool_result":
            let fields = Self.fields(text)
            let name = fields["toolName"] ?? row["toolName"] ?? fields["tool"]
            let server = fields["server"] ?? fields["serverName"] ?? row["server"]
            toolName = Self.tool(name, server: server)
            // Only project known target fields, never serialize arbitrary input into the list.
            let input = fields["input"] as? Fields ?? fields["arguments"] as? Fields ?? [:]
            let target = ["query", "pattern", "identifier", "fileName", "path", "store", "title"]
                .lazy.compactMap { Self.line(input[$0]) }.first
            let host = (input["url"] as? String).flatMap { URL(string: $0)?.host }
            summary = target ?? Self.line(host) ?? label
        case "file_change", "plan", "subagent", "background_task", "question", "user_input_request",
             "proposed_plan", "todo_list", "notification", "system_notice", "error":
            summary = label
            toolName = nil
        default:
            summary = nil
            toolName = nil
        }
    }

    private static func line(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let line = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > 120 ? String(line.prefix(119)) + "…" : line
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let name = value as? String, !name.isEmpty, name.count <= 160,
              name.allSatisfy({ $0.isLetter || $0.isNumber || "_.-".contains($0) }) else { return nil }
        return name
    }

    private static func tool(_ value: Any?, server: Any?) -> String? {
        guard let name = identifier(value) else { return nil }
        if let server = identifier(server), !name.hasPrefix("mcp__"), !name.hasPrefix(server + ".") {
            return "\(server) · \(name)"
        }
        if name.hasPrefix("mcp__"), let split = name.dropFirst(5).range(of: "__") {
            return "\(name.dropFirst(5)[..<split.lowerBound]) · \(name[split.upperBound...])"
        }
        if let dot = name.lastIndex(of: ".") {
            return "\(name[..<dot]) · \(name[name.index(after: dot)...])"
        }
        return name
    }

    private static func command(_ input: String) -> (name: String?, action: String?) {
        guard let line = input.split(separator: "\n", maxSplits: 1).first else { return (nil, nil) }
        var words = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        if let shell = words.first?.split(separator: "/").last, ["sh", "zsh", "bash"].contains(shell),
           words.count == 3, ["-lc", "-c"].contains(words[1]) {
            let script = words[2].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            words = script.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        }
        guard let first = words.first?.split(separator: "/").last,
              let name = identifier(String(first)) else { return (nil, nil) }
        // Keep useful subcommands without arguments, environment variables or shell output.
        if ["git", "swift", "npm", "pnpm", "cargo", "docker"].contains(name), words.count > 1,
           words[1].count <= 32, words[1].allSatisfy({ $0.isLetter || $0 == "-" }), !words[1].hasPrefix("-") {
            return (name, "\(name) \(words[1])")
        }
        return (name, nil)
    }

    private static func fields(_ text: String) -> Fields {
        func decode(_ json: String) -> Fields? {
            try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? Fields
        }
        if let fields = decode(text) { return fields }
        // T3 pages can end mid-result or mid-input. Decode only a complete object prefix
        // before that field, so nested output never supplies a tool name or search query.
        for key in ["output", "results", "input", "arguments"] {
            if let cut = text.range(of: ",\\s*\"\(key)\"\\s*:", options: .regularExpression),
               let fields = decode(String(text[..<cut.lowerBound]) + "}") {
                return fields
            }
        }
        return [:]
    }
}
