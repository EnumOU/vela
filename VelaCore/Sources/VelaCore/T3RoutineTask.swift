import CryptoKit
import Foundation

// MARK: - Prompt Contract

/// Deterministic, versioned prompt suffix for routine-created tasks.
public enum RoutineTaskPromptContract: Sendable {
    public static let currentVersion = 1
    public static let fenceTag = "vela-tasks"

    public struct SplitPrompt: Equatable, Sendable {
        public let prompt: String
        public let hasContract: Bool
        public let version: Int?

        public init(prompt: String, hasContract: Bool, version: Int?) {
            self.prompt = prompt
            self.hasContract = hasContract
            self.version = version
        }
    }

    /// Exact v1 suffix appended to an opted-in routine's prompt.
    /// Avoids triple backticks inside the prompt itself so Markdown and speech cleaners
    /// never mistake the instructions for a fenced code block.
    public static let v1Suffix = """


    [Vela Tasks v1]
    Use only the sources relevant to this routine. Leave all sources unchanged. Do not send anything or take action on findings.
    Write the normal human briefing first, then finish with one trailing Markdown fenced code block tagged `vela-tasks` containing a single JSON object:
    - Required fields: "version": 1, "coverage": "complete" | "partial" | "unavailable", "issues": [short explanations of any limitations], "tasks": [...].
    - If no source could be checked, use "unavailable" and an empty tasks array. Include only confirmed items needing my attention. If none, use [].
    - Each task needs "source" (a stable short token identifying the source, including account or location if needed), "key" ("<item_id>:<action_kind>"), and "title" (plain text, 1-160 characters). Reuse the same source and key across runs, including deadline changes. Omit the key if uncertain.
    - Use ASCII letters, digits, underscores or hyphens for identifiers, starting with a letter or digit. Limit identifiers to 128 characters and action_kind to 80. Never use a date or run ID as item_id or revision.
    - Optional fields: "summary" (plain text, up to 400 characters), "dueAt" (ISO-8601 with offset or YYYY-MM-DD), "revision" (stable ID of the latest material change), "sourceURL" (direct HTTPS link), "action" ("review" or "draft_reply"), "threadId" (stable parent ID if applicable, otherwise omit). Keep parent IDs consistent across runs.
    """

    // Match only the exact historical suffixes, never a user's similarly marked prose.
    private static let legacySuffixes: [(byteCount: Int, digest: String)] = [
        (1302, "LsbkwG7osjWY01CTn9aRp5S0H6xsROwmDrswfcGXOeE="),
        (1462, "4Wq9BNNdCIiAfZCfeoY/oOcu5oFL5GetFVLNAlmW6qc="),
    ]

    private static func suffixStart(in prompt: String) -> String.Index? {
        if prompt.hasSuffix(v1Suffix) { return prompt.index(prompt.endIndex, offsetBy: -v1Suffix.count) }
        for (byteCount, digest) in legacySuffixes {
            let tail = prompt.utf8.suffix(byteCount)
            guard tail.starts(with: "\n\n[Vela Tasks v1".utf8),
                  Data(SHA256.hash(data: Data(tail))).base64EncodedString() == digest else { continue }
            return tail.startIndex
        }
        return nil
    }

    public static func hasContract(_ prompt: String) -> Bool {
        suffixStart(in: prompt) != nil
    }

    public static func split(_ prompt: String) -> SplitPrompt {
        var base = prompt
        while let start = suffixStart(in: base) {
            base.removeSubrange(start...)
        }
        let hasContract = base != prompt
        return SplitPrompt(prompt: base, hasContract: hasContract, version: hasContract ? currentVersion : nil)
    }

    public static func strip(_ prompt: String) -> String {
        split(prompt).prompt
    }

    /// Applies or removes the exact versioned suffix idempotently while preserving
    /// unrelated prompts and Markdown when disabled.
    public static func decorate(_ prompt: String, enabled: Bool = true) -> String {
        let parts = split(prompt)
        guard enabled else { return parts.prompt }
        guard !parts.prompt.allSatisfy(\.isWhitespace) else { return "" }
        return parts.prompt + v1Suffix
    }
}

// MARK: - Typed Payload & Identity Models

public enum RoutineTaskCoverage: String, Codable, CaseIterable, Hashable, Sendable {
    case complete
    case partial
    case unavailable
}

/// A report's stable source identifier. Stored as a single string for compatibility
/// with previously saved task identities and linked conversations.
public struct RoutineTaskSource: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public static let routine = RoutineTaskSource(rawValue: "routine")!

    public init?(rawValue: String) {
        guard RoutineTaskExtractor.isValidIdentifier(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    func draftPrompt(action: RoutineTaskAction, threadId: String?, key: RoutineTaskObligationKey?, language: VoiceLanguage) -> String? {
        action.draftPrompt(threadId: threadId, language: language, source: self, key: key)
    }
}

public enum RoutineTaskAction: String, Codable, CaseIterable, Hashable, Sendable {
    case draftReply = "draft_reply"
    case review = "review"

    /// Only validated identifiers may enter the editable draft, including after a store reload.
    public func draftPrompt(
        threadId: String?, language: VoiceLanguage = .englishUS,
        source: RoutineTaskSource? = nil, key: RoutineTaskObligationKey? = nil
    ) -> String? {
        guard let threadId, RoutineTaskExtractor.isValidIdentifier(threadId) else { return nil }
        if let key, RoutineTaskObligationKey(rawValue: key.rawValue) != key { return nil }
        let reference = [source?.rawValue, threadId == key?.originalMessageId ? nil : threadId, key?.rawValue]
            .compactMap { $0 }.joined(separator: " / ")
        switch self {
        case .draftReply:
            return language == .estonian
                ? "Vaata üle „\(reference)“. Kontrolli tähtaega ja koosta siin vastuse mustand. Ära saada ega muuda midagi."
                : "Review “\(reference)”. Check the deadline and draft a reply here for my review. Do not send or change anything."
        case .review:
            return language == .estonian
                ? "Vaata üle „\(reference)“ ja selgita, mis vajab veel minu tähelepanu. Ära saada ega muuda midagi."
                : "Review “\(reference)” and explain what still needs my attention. Do not send or change anything."
        }
    }

    public static func draftPrompt(
        rawAction: String?,
        threadId: String?,
        language: VoiceLanguage = .englishUS
    ) -> String? {
        let resolved = rawAction.flatMap(Self.init(rawValue:)) ?? .review
        return resolved.draftPrompt(threadId: threadId, language: language)
    }
}

public struct RoutineTaskCalendarDate: Hashable, Codable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public var isoString: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public init?(year: Int, month: Int, day: Int) {
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        calendar.timeZone = utc
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = utc
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 12
        guard let date = calendar.date(from: comps) else { return nil }
        let verified = calendar.dateComponents([.year, .month, .day], from: date)
        guard verified.year == year, verified.month == month, verified.day == day else {
            return nil
        }
        self.year = year
        self.month = month
        self.day = day
    }

    public init?(isoString: String) {
        guard let match = isoString.wholeMatch(of: #/^([0-9]{4})-([0-9]{2})-([0-9]{2})$/#),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3) else {
            return nil
        }
        self.init(year: year, month: month, day: day)
    }
}

public enum RoutineTaskDueDate: Hashable, Codable, Sendable {
    /// Exact instant from an ISO-8601 timestamp with an explicit offset (`Z` or `±HH:MM`).
    case timestamp(Date)
    /// Calendar date from a strict `YYYY-MM-DD` string, due through the end of that day locally.
    case dateOnly(RoutineTaskCalendarDate)

    public static func parse(_ raw: String) -> RoutineTaskDueDate? {
        if let date = RoutineTaskCalendarDate(isoString: raw) {
            return .dateOnly(date)
        }
        if let instant = parseTimestampWithOffset(raw) {
            return .timestamp(instant)
        }
        return nil
    }

    private static func parseTimestampWithOffset(_ raw: String) -> Date? {
        let pattern = #/^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,9}))?(Z|([+-])([0-9]{2}):([0-9]{2}))$/#
        guard let match = raw.wholeMatch(of: pattern),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
              let hour = Int(match.4), let minute = Int(match.5), let second = Int(match.6),
              RoutineTaskCalendarDate(year: year, month: month, day: day) != nil,
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
            return nil
        }

        let offsetSeconds: Int
        if match.8 == "Z" {
            offsetSeconds = 0
        } else {
            guard let sign = match.9,
                  let offsetHourStr = match.10, let offsetMinuteStr = match.11,
                  let offsetHour = Int(offsetHourStr), let offsetMinute = Int(offsetMinuteStr),
                  (0...23).contains(offsetHour), (0...59).contains(offsetMinute) else {
                return nil
            }
            let magnitude = offsetHour * 3600 + offsetMinute * 60
            offsetSeconds = sign == "-" ? -magnitude : magnitude
        }

        let fractionalSeconds: TimeInterval
        if let fraction = match.7 {
            guard let parsed = Double("0." + fraction) else { return nil }
            fractionalSeconds = parsed
        } else {
            fractionalSeconds = 0
        }

        var calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        calendar.timeZone = utc
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = utc
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let localAsUTC = calendar.date(from: comps) else { return nil }
        return localAsUTC.addingTimeInterval(-TimeInterval(offsetSeconds) + fractionalSeconds)
    }
}

/// Stable item and action identifiers. The originalMessageId field retains its
/// persisted name for compatibility with existing task records.
public struct RoutineTaskObligationKey: Hashable, Codable, Sendable {
    public let originalMessageId: String
    public let obligationKind: String

    public var rawValue: String {
        "\(originalMessageId):\(obligationKind)"
    }

    public init?(originalMessageId: String, obligationKind: String) {
        guard RoutineTaskExtractor.isValidItemIDToken(originalMessageId),
              RoutineTaskExtractor.isValidObligationKind(obligationKind) else {
            return nil
        }
        self.originalMessageId = originalMessageId
        self.obligationKind = obligationKind.lowercased()
    }

    public init?(rawValue: String) {
        guard rawValue.count <= 256 else { return nil }
        let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        self.init(originalMessageId: String(parts[0]), obligationKind: String(parts[1]))
    }
}

/// Server, local account, and verified project scope for all routine task state.
public struct RoutineTaskScope: Hashable, Codable, Sendable {
    public let serverId: UUID
    public let accountId: String
    public let projectId: String

    public init(serverId: UUID, accountId: String, projectId: String) {
        self.serverId = serverId
        self.accountId = accountId
        self.projectId = projectId
    }

    public var canonicalID: String {
        CanonicalKeyEncoding.encode(["scope", serverId.uuidString.lowercased(), accountId, projectId])
    }
}

/// Limits matching to a single routine unless a verified stable mailbox identity exists.
public enum RoutineTaskMailboxScope: Hashable, Codable, Sendable {
    case routine(String)
    case mailbox(String)

    public var canonicalID: String {
        switch self {
        case .routine(let routineId):
            return CanonicalKeyEncoding.encode(["routine", routineId])
        case .mailbox(let mailbox):
            return CanonicalKeyEncoding.encode(["mailbox", mailbox])
        }
    }
}

/// Collision-free structured identity for a verified routine task finding.
public struct RoutineTaskIdentity: Hashable, Codable, Sendable {
    public let scope: RoutineTaskScope
    public let source: RoutineTaskSource
    public let mailboxScope: RoutineTaskMailboxScope
    public let threadId: String
    public let obligationKey: RoutineTaskObligationKey

    public init(
        scope: RoutineTaskScope,
        source: RoutineTaskSource = .routine,
        mailboxScope: RoutineTaskMailboxScope,
        threadId: String,
        obligationKey: RoutineTaskObligationKey
    ) {
        self.scope = scope
        self.source = source
        self.mailboxScope = mailboxScope
        self.threadId = threadId
        self.obligationKey = obligationKey
    }

    public var canonicalID: String {
        CanonicalKeyEncoding.encode([
            "task",
            scope.serverId.uuidString.lowercased(),
            scope.accountId,
            scope.projectId,
            source.rawValue,
            mailboxScope.canonicalID,
            threadId,
            obligationKey.originalMessageId,
            obligationKey.obligationKind
        ])
    }
}

/// Collision-free identity for a weak or ambiguous suggestion within one routine run.
public struct RoutineTaskSuggestionID: Hashable, Codable, Sendable {
    public let scope: RoutineTaskScope
    public let routineId: String
    public let boundThreadId: String
    public let runId: String
    public let itemIndex: Int

    public init(
        scope: RoutineTaskScope,
        routineId: String,
        boundThreadId: String,
        runId: String,
        itemIndex: Int
    ) {
        self.scope = scope
        self.routineId = routineId
        self.boundThreadId = boundThreadId
        self.runId = runId
        self.itemIndex = itemIndex
    }

    public var canonicalID: String {
        CanonicalKeyEncoding.encode([
            "suggestion",
            scope.serverId.uuidString.lowercased(),
            scope.accountId,
            scope.projectId,
            routineId,
            boundThreadId,
            runId,
            String(itemIndex)
        ])
    }
}

public enum RoutineTaskDroppedField: String, Codable, Hashable, Sendable {
    case threadId
    case key
    case mailbox
    case summary
    case dueAt
    case revision
    case sourceURL
    case action
}

public struct RoutineTaskFinding: Equatable, Hashable, Codable, Sendable {
    public let itemIndex: Int
    public let source: RoutineTaskSource
    public let mailbox: String?
    public let threadId: String
    public let key: RoutineTaskObligationKey
    public let title: String
    public let summary: String?
    public let dueAt: RoutineTaskDueDate?
    public let revision: String?
    public let sourceURL: URL?
    /// An omitted action defaults to review for a new finding, but must not
    /// overwrite a previously reported action during reconciliation.
    public let reportedAction: RoutineTaskAction?
    public var action: RoutineTaskAction { reportedAction ?? .review }
    public let droppedFields: [RoutineTaskDroppedField]

    public init(
        itemIndex: Int,
        source: RoutineTaskSource = .routine,
        mailbox: String? = nil,
        threadId: String,
        key: RoutineTaskObligationKey,
        title: String,
        summary: String? = nil,
        dueAt: RoutineTaskDueDate? = nil,
        revision: String? = nil,
        sourceURL: URL? = nil,
        action: RoutineTaskAction? = nil,
        droppedFields: [RoutineTaskDroppedField] = []
    ) {
        self.itemIndex = itemIndex
        self.source = source
        self.mailbox = mailbox
        self.threadId = threadId
        self.key = key
        self.title = title
        self.summary = summary
        self.dueAt = dueAt
        self.revision = revision
        self.sourceURL = sourceURL
        self.reportedAction = action
        self.droppedFields = droppedFields
    }

    public func identity(in scope: RoutineTaskScope, routineId: String) -> RoutineTaskIdentity {
        let mailboxScope: RoutineTaskMailboxScope = mailbox.map { .mailbox($0) } ?? .routine(routineId)
        return RoutineTaskIdentity(
            scope: scope,
            source: source,
            mailboxScope: mailboxScope,
            threadId: threadId,
            obligationKey: key
        )
    }

    public func draftPrompt(language: VoiceLanguage = .englishUS) -> String? {
        source.draftPrompt(action: action, threadId: threadId, key: key, language: language)
    }
}

public enum RoutineTaskSuggestionReason: String, Codable, Hashable, Sendable {
    case missingOrInvalidThreadId
    case missingOrInvalidKey
    case ambiguousMailbox
    case conflictingDuplicate
}

public struct RoutineTaskSuggestion: Equatable, Hashable, Codable, Sendable {
    public let itemIndex: Int
    public let source: RoutineTaskSource
    public let mailbox: String?
    public let threadId: String?
    public let key: RoutineTaskObligationKey?
    public let title: String
    public let summary: String?
    public let dueAt: RoutineTaskDueDate?
    public let revision: String?
    public let sourceURL: URL?
    public let action: RoutineTaskAction
    public let reasons: [RoutineTaskSuggestionReason]
    public let droppedFields: [RoutineTaskDroppedField]

    public init(
        itemIndex: Int,
        source: RoutineTaskSource = .routine,
        mailbox: String? = nil,
        threadId: String? = nil,
        key: RoutineTaskObligationKey? = nil,
        title: String,
        summary: String? = nil,
        dueAt: RoutineTaskDueDate? = nil,
        revision: String? = nil,
        sourceURL: URL? = nil,
        action: RoutineTaskAction = .review,
        reasons: [RoutineTaskSuggestionReason],
        droppedFields: [RoutineTaskDroppedField] = []
    ) {
        self.itemIndex = itemIndex
        self.source = source
        self.mailbox = mailbox
        self.threadId = threadId
        self.key = key
        self.title = title
        self.summary = summary
        self.dueAt = dueAt
        self.revision = revision
        self.sourceURL = sourceURL
        self.action = action
        self.reasons = reasons
        self.droppedFields = droppedFields
    }

    public func suggestionID(
        in scope: RoutineTaskScope,
        routineId: String,
        boundThreadId: String,
        runId: String
    ) -> RoutineTaskSuggestionID {
        RoutineTaskSuggestionID(
            scope: scope,
            routineId: routineId,
            boundThreadId: boundThreadId,
            runId: runId,
            itemIndex: itemIndex
        )
    }

    public func draftPrompt(language: VoiceLanguage = .englishUS) -> String? {
        source.draftPrompt(action: action, threadId: threadId, key: key, language: language)
    }
}

public enum RoutineTaskSkipReason: String, Codable, Hashable, Sendable {
    case notAnObject
    case missingSource
    case unsupportedSource
    case missingTitle
    case invalidTitle
}

public struct RoutineTaskSkippedItem: Equatable, Hashable, Codable, Sendable {
    public let itemIndex: Int
    public let reason: RoutineTaskSkipReason

    public init(itemIndex: Int, reason: RoutineTaskSkipReason) {
        self.itemIndex = itemIndex
        self.reason = reason
    }
}

public struct RoutineTaskKeyConflict: Equatable, Hashable, Codable, Sendable {
    public let source: RoutineTaskSource
    public let mailbox: String?
    public let key: RoutineTaskObligationKey
    public let itemIndices: [Int]

    public init(source: RoutineTaskSource, mailbox: String?, key: RoutineTaskObligationKey, itemIndices: [Int]) {
        self.source = source
        self.mailbox = mailbox
        self.key = key
        self.itemIndices = itemIndices
    }
}

public struct RoutineTaskEnvelope: Equatable, Sendable {
    public let version: Int
    public let coverage: RoutineTaskCoverage
    public let issues: [String]
    public let tasks: [RoutineTaskFinding]
    public let suggestions: [RoutineTaskSuggestion]
    public let skippedItems: [RoutineTaskSkippedItem]
    public let conflicts: [RoutineTaskKeyConflict]
    public let ignoredTaskCount: Int

    public init(
        version: Int,
        coverage: RoutineTaskCoverage,
        issues: [String],
        tasks: [RoutineTaskFinding],
        suggestions: [RoutineTaskSuggestion] = [],
        skippedItems: [RoutineTaskSkippedItem] = [],
        conflicts: [RoutineTaskKeyConflict] = [],
        ignoredTaskCount: Int = 0
    ) {
        self.version = version
        self.coverage = coverage
        self.issues = issues
        self.tasks = tasks
        self.suggestions = suggestions
        self.skippedItems = skippedItems
        self.conflicts = conflicts
        self.ignoredTaskCount = ignoredTaskCount
    }

    /// True only when the agent reported complete coverage and emitted an empty `tasks` array.
    /// Still never implies previously tracked tasks were completed.
    public var isCompleteEmpty: Bool {
        coverage == .complete
            && tasks.isEmpty
            && suggestions.isEmpty
            && skippedItems.isEmpty
            && conflicts.isEmpty
    }

    public var hasWarnings: Bool {
        coverage != .complete
            || tasks.contains { !$0.droppedFields.isEmpty }
            || !issues.isEmpty
            || !suggestions.isEmpty
            || !skippedItems.isEmpty
            || !conflicts.isEmpty
            || ignoredTaskCount > 0
    }
}

public enum RoutineTaskExtractionFailure: Equatable, Sendable {
    case unclosedBlock
    case nonTrailingBlock
    case multipleBlocks
    case malformedJSON
    case expectedObject
    case missingField(String)
    case invalidField(String)
    case unsupportedVersion(Int)
}

public enum RoutineTaskExtractionOutcome: Equatable, Sendable {
    case complete
    case completeEmpty
    case partial
    case unavailable
    case absent
    case invalid
}

public enum RoutineTaskExtractionResult: Equatable, Sendable {
    case absent
    case invalid(RoutineTaskExtractionFailure)
    case extracted(RoutineTaskEnvelope)

    public var envelope: RoutineTaskEnvelope? {
        if case .extracted(let envelope) = self { return envelope }
        return nil
    }

    public var outcome: RoutineTaskExtractionOutcome {
        switch self {
        case .absent:
            return .absent
        case .invalid:
            return .invalid
        case .extracted(let envelope):
            switch envelope.coverage {
            case .complete:
                return envelope.isCompleteEmpty ? .completeEmpty : .complete
            case .partial:
                return .partial
            case .unavailable:
                return .unavailable
            }
        }
    }
}

// MARK: - Extractor & Validation

public enum RoutineTaskExtractor: Sendable {
    public static let maxTitleLength = 160
    public static let maxSummaryLength = 400
    public static let maxIssueLength = 280
    public static let maxIdentifierLength = 128
    public static let maxObligationKindLength = 80
    public static let maxURLLength = 2048

    /// Removes only a trailing `vela-tasks` fenced block (even when malformed or unclosed)
    /// for human display, previews, and speech. Preserves unrelated Markdown and code fences.
    /// Display cleanup alone can never create a task.
    public static func displayText(from raw: String) -> String {
        let blocks = scanFencedBlocks(in: raw)
        guard let last = blocks.last, last.isVelaTasks, last.isTrailing else {
            return raw
        }
        return trimTrailingSeparator(raw[..<last.openingStart])
    }

    /// Parses and validates a routine report's trailing `vela-tasks` v1 JSON block.
    public static func extract(from raw: String) -> RoutineTaskExtractionResult {
        let blocks = scanFencedBlocks(in: raw)
        let taskBlocks = blocks.filter(\.isVelaTasks)
        guard !taskBlocks.isEmpty else {
            return .absent
        }
        guard taskBlocks.count == 1, let block = taskBlocks.first else {
            return .invalid(.multipleBlocks)
        }
        guard block.isClosed else {
            return .invalid(.unclosedBlock)
        }
        guard block.isTrailing else {
            return .invalid(.nonTrailingBlock)
        }

        let body = Data(raw[block.bodyStart..<block.bodyEnd].utf8)
        guard let root = try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed) else {
            return .invalid(.malformedJSON)
        }
        guard let fields = root as? [String: Any] else { return .invalid(.expectedObject) }
        for field in ["version", "coverage", "issues", "tasks"] where fields[field] == nil {
            return .invalid(.missingField(field))
        }
        // JSON booleans also bridge to integer NSNumber values.
        guard let number = fields["version"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let version = number as? Int else { return .invalid(.invalidField("version")) }
        guard version == RoutineTaskPromptContract.currentVersion else {
            return .invalid(.unsupportedVersion(version))
        }
        guard let rawCoverage = fields["coverage"] as? String,
              let coverage = RoutineTaskCoverage(rawValue: rawCoverage) else {
            return .invalid(.invalidField("coverage"))
        }
        guard let rawIssues = fields["issues"] as? [String] else { return .invalid(.invalidField("issues")) }
        let issues = rawIssues.compactMap { sanitizePlainText($0, maxLength: maxIssueLength) }
        guard let rawTasks = fields["tasks"] as? [Any] else { return .invalid(.invalidField("tasks")) }

        // Ignore all findings when source access was unavailable.
        if coverage == .unavailable {
            return .extracted(RoutineTaskEnvelope(
                version: version,
                coverage: .unavailable,
                issues: issues,
                tasks: [],
                suggestions: [],
                skippedItems: [],
                conflicts: [],
                ignoredTaskCount: rawTasks.count
            ))
        }

        var stableCandidates: [RoutineTaskFinding] = []
        var suggestions: [RoutineTaskSuggestion] = []
        var skippedItems: [RoutineTaskSkippedItem] = []

        for (index, item) in rawTasks.enumerated() {
            switch validateItem(item, index: index) {
            case .finding(let finding):
                stableCandidates.append(finding)
            case .suggestion(let suggestion):
                suggestions.append(suggestion)
            case .skipped(let skipped):
                skippedItems.append(skipped)
            }
        }

        let (tasks, allSuggestions, conflicts) = resolveDuplicatesAndConflicts(
            stableCandidates,
            weakSuggestions: suggestions
        )

        return .extracted(RoutineTaskEnvelope(
            version: version,
            coverage: coverage,
            issues: issues,
            tasks: tasks,
            suggestions: allSuggestions,
            skippedItems: skippedItems,
            conflicts: conflicts,
            ignoredTaskCount: 0
        ))
    }

    // MARK: - Public Field Validators

    /// Validates a bounded source identifier token (rejects whitespace, URLs, control chars, and free text).
    public static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maxIdentifierLength else { return false }
        var iterator = value.unicodeScalars.makeIterator()
        guard let first = iterator.next(), isASCIIAlphanumeric(first) else { return false }
        while let scalar = iterator.next() {
            guard isASCIIAlphanumeric(scalar) || scalar == "_" || scalar == "-" else {
                return false
            }
        }
        return true
    }

    /// Validates a stable item ID token used for obligation keys and revisions,
    /// additionally rejecting date-only strings and obvious routine run ID prefixes.
    public static func isValidItemIDToken(_ value: String) -> Bool {
        guard isValidIdentifier(value) else { return false }
        if RoutineTaskCalendarDate(isoString: value) != nil {
            return false
        }
        let lowered = value.lowercased()
        if lowered.hasPrefix("run-") || lowered.hasPrefix("run_")
            || lowered.hasPrefix("routine-run-") || lowered.hasPrefix("routine_run_") {
            return false
        }
        return true
    }

    /// Validates the `<obligation_kind>` segment of a structured task key.
    public static func isValidObligationKind(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maxObligationKindLength else { return false }
        var iterator = value.unicodeScalars.makeIterator()
        guard let first = iterator.next(), isASCIIAlphanumeric(first) else { return false }
        while let scalar = iterator.next() {
            guard isASCIIAlphanumeric(scalar) || scalar == "_" || scalar == "-" else {
                return false
            }
        }
        return true
    }

    /// Accepts only an absolute HTTPS URL without embedded credentials on the standard port.
    public static func validatedSourceURL(_ raw: String) -> URL? {
        guard !raw.isEmpty, raw.count <= maxURLLength else { return nil }
        guard !raw.unicodeScalars.contains(where: {
            isDisallowedControl($0) || $0.properties.isWhitespace || $0 == "\\"
        }) else {
            return nil
        }
        guard raw.lowercased().hasPrefix("https://") else { return nil }
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              host.unicodeScalars.allSatisfy({ isASCIIAlphanumeric($0) || $0 == "." || $0 == "-" }),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-")
              }),
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              components.port == nil || components.port == 443,
              let url = components.url else {
            return nil
        }
        return url
    }

    // MARK: - Item Validation

    private enum ValidatedItem {
        case finding(RoutineTaskFinding)
        case suggestion(RoutineTaskSuggestion)
        case skipped(RoutineTaskSkippedItem)
    }

    private static func validateItem(_ item: Any, index: Int) -> ValidatedItem {
        func skip(_ reason: RoutineTaskSkipReason) -> ValidatedItem {
            .skipped(.init(itemIndex: index, reason: reason))
        }
        guard let fields = item as? [String: Any] else { return skip(.notAnObject) }
        guard let rawSource = fields["source"] else { return skip(.missingSource) }
        guard let sourceString = rawSource as? String,
              let source = RoutineTaskSource(rawValue: sourceString) else { return skip(.unsupportedSource) }
        guard let rawTitle = fields["title"] else { return skip(.missingTitle) }
        guard let titleString = rawTitle as? String,
              let title = validatedTitle(titleString) else { return skip(.invalidTitle) }

        var droppedFields: [RoutineTaskDroppedField] = []
        var suggestionReasons: [RoutineTaskSuggestionReason] = []
        func optional<T>(_ field: RoutineTaskDroppedField, _ parse: (String) -> T?) -> T? {
            guard let raw = fields[field.rawValue], !(raw is NSNull) else { return nil }
            guard let string = raw as? String, let value = parse(string) else {
                droppedFields.append(field)
                return nil
            }
            return value
        }

        let obligationKey = optional(.key, RoutineTaskObligationKey.init(rawValue:))
        // Unthreaded sources use the stable item ID. Never silently replace a malformed parent ID.
        let threadId = fields["threadId"] == nil
            ? obligationKey?.originalMessageId
            : optional(.threadId) { isValidIdentifier($0) ? $0 : nil }
        if threadId == nil { suggestionReasons.append(.missingOrInvalidThreadId) }
        if obligationKey == nil { suggestionReasons.append(.missingOrInvalidKey) }

        // A model-authored field cannot establish a trusted cross-routine mailbox.
        // Leave the finding routine-scoped until the connector supplies that identity.
        if let claim = fields["mailbox"], !(claim is NSNull) {
            droppedFields.append(.mailbox)
            suggestionReasons.append(.ambiguousMailbox)
        }
        let summary: String? = optional(.summary) { value in
            guard !value.unicodeScalars.contains(where: isDisallowedNonWhitespaceControl) else { return nil }
            return sanitizePlainText(value, maxLength: maxSummaryLength)
        }
        let dueAt = optional(.dueAt, RoutineTaskDueDate.parse)
        let revision = optional(.revision) { isValidItemIDToken($0) ? $0 : nil }
        let sourceURL = optional(.sourceURL, validatedSourceURL)
        let action = optional(.action, RoutineTaskAction.init(rawValue:))

        if let threadId, let obligationKey, suggestionReasons.isEmpty {
            return .finding(RoutineTaskFinding(
                itemIndex: index,
                source: source,
                mailbox: nil,
                threadId: threadId,
                key: obligationKey,
                title: title,
                summary: summary,
                dueAt: dueAt,
                revision: revision,
                sourceURL: sourceURL,
                action: action,
                droppedFields: droppedFields
            ))
        }

        return .suggestion(RoutineTaskSuggestion(
            itemIndex: index,
            source: source,
            mailbox: nil,
            threadId: threadId,
            key: obligationKey,
            title: title,
            summary: summary,
            dueAt: dueAt,
            revision: revision,
            sourceURL: sourceURL,
            action: action ?? .review,
            reasons: suggestionReasons,
            droppedFields: droppedFields
        ))
    }

    private struct DuplicateGroupKey: Hashable {
        let source: RoutineTaskSource
        let mailbox: String?
        let key: RoutineTaskObligationKey
    }

    private struct FindingFingerprint: Equatable {
        let source: RoutineTaskSource
        let mailbox: String?
        let threadId: String
        let key: RoutineTaskObligationKey
        let title: String
        let summary: String?
        let dueAt: RoutineTaskDueDate?
        let revision: String?
        let sourceURL: URL?
        let action: RoutineTaskAction

        init(_ finding: RoutineTaskFinding) {
            source = finding.source
            mailbox = finding.mailbox
            threadId = finding.threadId
            key = finding.key
            title = finding.title
            summary = finding.summary
            dueAt = finding.dueAt
            revision = finding.revision
            sourceURL = finding.sourceURL
            action = finding.action
        }
    }

    private static func resolveDuplicatesAndConflicts(
        _ candidates: [RoutineTaskFinding],
        weakSuggestions: [RoutineTaskSuggestion]
    ) -> ([RoutineTaskFinding], [RoutineTaskSuggestion], [RoutineTaskKeyConflict]) {
        var grouped: [DuplicateGroupKey: [RoutineTaskFinding]] = [:]
        var orderedKeys: [DuplicateGroupKey] = []

        for candidate in candidates {
            let groupKey = DuplicateGroupKey(source: candidate.source, mailbox: candidate.mailbox, key: candidate.key)
            if grouped[groupKey] == nil {
                orderedKeys.append(groupKey)
            }
            grouped[groupKey, default: []].append(candidate)
        }

        var weakByKey: [DuplicateGroupKey: [Int]] = [:]
        for (offset, suggestion) in weakSuggestions.enumerated() {
            if let key = suggestion.key {
                let groupKey = DuplicateGroupKey(source: suggestion.source, mailbox: suggestion.mailbox, key: key)
                weakByKey[groupKey, default: []].append(offset)
            }
        }

        var updatedWeakSuggestions = weakSuggestions
        var findings: [RoutineTaskFinding] = []
        var demotedSuggestions: [RoutineTaskSuggestion] = []
        var conflicts: [RoutineTaskKeyConflict] = []

        for groupKey in orderedKeys {
            guard let items = grouped[groupKey], let first = items.first else { continue }
            let collidingWeakOffsets = weakByKey[groupKey] ?? []

            if items.count == 1 && collidingWeakOffsets.isEmpty {
                findings.append(first)
                continue
            }

            let reference = FindingFingerprint(first)
            let isExactDuplicate = collidingWeakOffsets.isEmpty
                && items.dropFirst().allSatisfy { FindingFingerprint($0) == reference }

            if isExactDuplicate {
                findings.append(first)
            } else {
                var conflictingIndices = items.map(\.itemIndex)
                for offset in collidingWeakOffsets {
                    let weak = updatedWeakSuggestions[offset]
                    conflictingIndices.append(weak.itemIndex)
                    if !weak.reasons.contains(.conflictingDuplicate) {
                        updatedWeakSuggestions[offset] = RoutineTaskSuggestion(
                            itemIndex: weak.itemIndex,
                            source: weak.source,
                            mailbox: weak.mailbox,
                            threadId: weak.threadId,
                            key: weak.key,
                            title: weak.title,
                            summary: weak.summary,
                            dueAt: weak.dueAt,
                            revision: weak.revision,
                            sourceURL: weak.sourceURL,
                            action: weak.action,
                            reasons: weak.reasons + [.conflictingDuplicate],
                            droppedFields: weak.droppedFields
                        )
                    }
                }
                conflicts.append(RoutineTaskKeyConflict(
                    source: groupKey.source,
                    mailbox: groupKey.mailbox,
                    key: groupKey.key,
                    itemIndices: conflictingIndices.sorted()
                ))
                for item in items {
                    demotedSuggestions.append(RoutineTaskSuggestion(
                        itemIndex: item.itemIndex,
                        source: item.source,
                        mailbox: item.mailbox,
                        threadId: item.threadId,
                        key: item.key,
                        title: item.title,
                        summary: item.summary,
                        dueAt: item.dueAt,
                        revision: item.revision,
                        sourceURL: item.sourceURL,
                        action: item.action,
                        reasons: [.conflictingDuplicate],
                        droppedFields: item.droppedFields
                    ))
                }
            }
        }

        let allSuggestions = (updatedWeakSuggestions + demotedSuggestions).sorted { $0.itemIndex < $1.itemIndex }
        return (findings, allSuggestions, conflicts)
    }

    // MARK: - String Validation Helpers

    private static func validatedTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxTitleLength else { return nil }
        guard !trimmed.unicodeScalars.contains(where: isDisallowedControl) else { return nil }
        return trimmed
    }

    private static func sanitizePlainText(_ raw: String, maxLength: Int) -> String? {
        let filteredScalars = raw.unicodeScalars.map { scalar -> UnicodeScalar in
            if isDisallowedNonWhitespaceControl(scalar) {
                return " "
            }
            return scalar
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= maxLength {
            return cleaned
        }
        let cutoff = cleaned.index(cleaned.startIndex, offsetBy: max(0, maxLength - 1))
        return String(cleaned[..<cutoff]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
    }

    private static func isDisallowedControl(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v <= 0x1F || (0x7F...0x9F).contains(v) {
            return true
        }
        return isBiDiControl(scalar)
    }

    private static func isDisallowedNonWhitespaceControl(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v == 0x09 || v == 0x0A || v == 0x0D {
            return false
        }
        return isDisallowedControl(scalar)
    }

    private static func isBiDiControl(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return v == 0x061C
            || v == 0x200E
            || v == 0x200F
            || (0x202A...0x202E).contains(v)
            || (0x2066...0x2069).contains(v)
    }

    // MARK: - CommonMark Fenced Block Scanner

    private struct FencedBlock {
        let openingStart: String.Index
        let bodyStart: String.Index
        let bodyEnd: String.Index
        let isVelaTasks: Bool
        let isClosed: Bool
        let isTrailing: Bool
    }

    private struct LineSlice {
        let start: String.Index
        let contentEnd: String.Index
        let nextStart: String.Index
    }

    private static func scanFencedBlocks(in text: String) -> [FencedBlock] {
        guard text.localizedCaseInsensitiveContains(RoutineTaskPromptContract.fenceTag) else { return [] }
        let lines = lineSlices(in: text)
        var blocks: [FencedBlock] = []
        var openFenceChar: Character?
        var openFenceLength = 0
        var openStart: String.Index?
        var openBodyStart: String.Index?
        var openIsVelaTasks = false

        for line in lines {
            let content = text[line.start..<line.contentEnd]
            if let fenceChar = openFenceChar {
                if isClosingFence(content, char: fenceChar, minLength: openFenceLength),
                   let start = openStart, let bodyStart = openBodyStart {
                    let trailing = text[line.nextStart...].allSatisfy(\.isWhitespace)
                    blocks.append(FencedBlock(
                        openingStart: start,
                        bodyStart: bodyStart,
                        bodyEnd: line.start,
                        isVelaTasks: openIsVelaTasks,
                        isClosed: true,
                        isTrailing: trailing
                    ))
                    openFenceChar = nil
                    openFenceLength = 0
                    openStart = nil
                    openBodyStart = nil
                    openIsVelaTasks = false
                }
            } else if let opening = parseOpeningFence(content) {
                openFenceChar = opening.char
                openFenceLength = opening.length
                openStart = line.start
                openBodyStart = line.nextStart
                openIsVelaTasks = opening.info.lowercased() == RoutineTaskPromptContract.fenceTag
            }
        }

        if openFenceChar != nil, let start = openStart, let bodyStart = openBodyStart {
            blocks.append(FencedBlock(
                openingStart: start,
                bodyStart: bodyStart,
                bodyEnd: text.endIndex,
                isVelaTasks: openIsVelaTasks,
                isClosed: false,
                isTrailing: true
            ))
        }

        return blocks
    }

    private static func lineSlices(in text: String) -> [LineSlice] {
        var result: [LineSlice] = []
        var index = text.startIndex
        while index < text.endIndex {
            let lineStart = index
            var contentEnd = index
            while contentEnd < text.endIndex && !isLineBreak(text[contentEnd]) {
                contentEnd = text.index(after: contentEnd)
            }
            let nextStart = contentEnd < text.endIndex ? text.index(after: contentEnd) : contentEnd
            result.append(LineSlice(start: lineStart, contentEnd: contentEnd, nextStart: nextStart))
            index = nextStart
        }
        return result
    }

    private static func isLineBreak(_ ch: Character) -> Bool {
        ch == "\n" || ch == "\r" || ch == "\r\n"
    }

    private static func parseOpeningFence(_ line: Substring) -> (char: Character, length: Int, info: String)? {
        var index = line.startIndex
        var leadingSpaces = 0
        while index < line.endIndex && line[index] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            index = line.index(after: index)
        }
        guard index < line.endIndex else { return nil }
        let fenceChar = line[index]
        guard fenceChar == "`" || fenceChar == "~" else { return nil }

        var count = 0
        while index < line.endIndex && line[index] == fenceChar {
            count += 1
            index = line.index(after: index)
        }
        guard count >= 3 else { return nil }

        let remainder = line[index...]
        if fenceChar == "`" && remainder.contains("`") {
            return nil
        }
        let info = remainder.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        return (fenceChar, count, info)
    }

    private static func isClosingFence(_ line: Substring, char: Character, minLength: Int) -> Bool {
        var index = line.startIndex
        var leadingSpaces = 0
        while index < line.endIndex && line[index] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            index = line.index(after: index)
        }
        var count = 0
        while index < line.endIndex && line[index] == char {
            count += 1
            index = line.index(after: index)
        }
        guard count >= minLength else { return false }
        return line[index...].allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func trimTrailingSeparator(_ prefix: Substring) -> String {
        var end = prefix.endIndex
        while end > prefix.startIndex {
            let prev = prefix.index(before: end)
            let ch = prefix[prev]
            if isLineBreak(ch) || ch == " " || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(prefix[..<end])
    }
}

// MARK: - Private JSON & Canonical Encoding Helpers

private enum CanonicalKeyEncoding {
    static func encode(_ parts: [String]) -> String {
        parts.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }
}
