import Foundation

public enum ConversationDestination: Hashable, Sendable {
    case today
    case new
    case thread(String)
    case routineTask(String)

    public var threadId: String? {
        if case .thread(let id) = self { return id }
        return nil
    }

    public var routineTaskId: String? {
        if case .routineTask(let id) = self { return id }
        return nil
    }
}

public struct ChatRoute: Hashable, Sendable {
    public let serverID: UUID
    public let destination: ConversationDestination

    /// Freeze an unresolved daily draft's destination across midnight and retries.
    public let dailyTitle: String?

    public init(serverID: UUID, destination: ConversationDestination, dailyTitle: String? = nil) {
        self.serverID = serverID
        self.destination = destination
        self.dailyTitle = destination == .today ? (dailyTitle ?? DailyStreamNaming.todayTitle()) : nil
    }
}

public enum VoiceLocalControl: Equatable, Sendable {
    case listInstances
    case switchInstance(name: String)
    case listThreads
    case listRoutines
}

public enum VoiceIntent: Equatable, Sendable {
    case newConversation(prompt: String? = nil)
    case stop
    case control(VoiceLocalControl)
    case message

    public init(_ transcript: String, serverNames: [String]? = nil) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        var phrase = trimmed.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["please ", "palun "] where phrase.hasPrefix(prefix) {
            phrase.removeFirst(prefix.count)
            phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        let words = phrase.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")

        if let newPrompt = Self.extractNewConversationPrompt(from: trimmed) {
            self = .newConversation(prompt: newPrompt.isEmpty ? nil : newPrompt)
        } else if ["stop", "cancel", "stop thread", "stop this thread", "cancel this task",
                   "peata", "lõpeta", "katkesta", "peata töö", "peata lõim"].contains(words) {
            self = .stop
        } else if ["list instances", "which instances", "mis instantsid"].contains(words) {
            self = .control(.listInstances)
        } else if ["list threads", "what s running", "mis töötab"].contains(words) {
            self = .control(.listThreads)
        } else if ["list routines", "routines", "rutiinid"].contains(words) {
            self = .control(.listRoutines)
        } else if let target = Self.extractSwitchTarget(from: phrase, serverNames: serverNames) {
            self = .control(.switchInstance(name: target))
        } else {
            self = .message
        }
    }

    /// Matches new-conversation phrases only as the whole utterance or as a leading command
    /// (e.g. "New thread", "New thread: check email", "Uus vestlus: kontrolli ilma").
    /// Returns `nil` if the utterance does not begin with a new-conversation command,
    /// `""` if it is a bare command, or the remaining prompt text otherwise.
    private static func extractNewConversationPrompt(from trimmed: String) -> String? {
        var remainder = trimmed[...]
        for polite in ["please", "palun"] {
            if let after = stripLeadingPhrase(polite, from: remainder) {
                remainder = after.drop(while: { $0.isWhitespace || $0 == "," })
                break
            }
        }
        let prefixes = [
            "start a new conversation",
            "start a new thread",
            "start a new chat",
            "start new conversation",
            "start new thread",
            "start new chat",
            "new conversation",
            "new thread",
            "new chat",
            "alusta uut vestlust",
            "alusta uus vestlus",
            "alusta uut",
            "uus vestlus",
            "uut vestlust"
        ]
        for prefix in prefixes {
            guard let after = stripLeadingPhrase(prefix, from: remainder) else { continue }
            let cleaned = String(after)
                .drop(while: { $0.isWhitespace || ":,;-–—".contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ".!?")).isEmpty {
                return ""
            }
            return cleaned
        }
        return nil
    }

    private static func stripLeadingPhrase(_ phrase: String, from text: Substring) -> Substring? {
        guard text.count >= phrase.count else { return nil }
        let end = text.index(text.startIndex, offsetBy: phrase.count)
        guard text[..<end].lowercased() == phrase else { return nil }
        if end == text.endIndex { return text[end...] }
        let next = text[end]
        guard !next.isLetter && !next.isNumber else { return nil }
        return text[end...]
    }

    private static func extractSwitchTarget(from phrase: String, serverNames: [String]?) -> String? {
        for prefix in ["switch to ", "switch server to ", "lülitu "] where phrase.hasPrefix(prefix) {
            let name = String(phrase.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            if let serverNames {
                let matches = serverNames.filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name }
                guard matches.count == 1 else { return nil }
            }
            return name
        }
        return nil
    }
}

extension T3ThreadMessage {
    public var stableID: String {
        if let itemId { return "item:\(itemId)" }
        if let position { return "position:\(position)" }
        return "\(runId ?? ""):\(createdAt ?? ""):\(role):\(text)"
    }
}

extension T3ThreadDetail {
    /// Preserve loaded history when a smaller polling window overlaps it.
    public func merging(_ page: Self, older: Bool = false) -> Self {
        guard threadId == page.threadId else { return self }
        var result = older ? self : page
        let first = older ? page : self
        let last = older ? self : page
        var rows = first.messages
        var indices: [String: Int] = [:]
        for (index, row) in rows.enumerated() { indices[row.stableID] = index }
        for row in last.messages {
            if let index = indices[row.stableID] {
                let loaded = rows[index]
                if row.isTruncated, !loaded.isTruncated, loaded.text.hasPrefix(row.text) {
                    continue
                }
                rows[index] = row
            } else {
                indices[row.stableID] = rows.count
                rows.append(row)
            }
        }
        if rows.allSatisfy({ $0.position != nil }) {
            rows.sort { ($0.position ?? 0) < ($1.position ?? 0) }
        }
        result.messages = rows
        result.earlierPosition = first.earlierPosition
        return result
    }
}

extension T3ModelSelection {
    public func isAvailable(in providers: [T3ProviderCapability]) -> Bool {
        guard let model = providers.first(where: { $0.driverKind == provider && $0.providerInstanceId == instanceId })?
            .models.first(where: { $0.id == self.model }) else { return false }
        guard let effortValue else { return true }
        return model.effortOption?.optionId == effortOptionId && model.effortOption?.values.contains(effortValue) == true
    }
}
