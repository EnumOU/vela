import Foundation

public enum T3RuntimeMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case approvalRequired = "approval-required"
    case autoAcceptEdits = "auto-accept-edits"
    case auto = "auto"
    case fullAccess = "full-access"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .approvalRequired: return "Approval Required"
        case .autoAcceptEdits: return "Auto-Accept Edits"
        case .auto: return "Auto"
        case .fullAccess: return "Full Access"
        }
    }
}

public enum T3AuthMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case oauth = "oauth"
    case bearerToken = "bearer"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .oauth: return "OAuth 2.1 (Pairing Code)"
        case .bearerToken: return "Bearer Token"
        }
    }
}

public struct T3InstanceConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var baseURLString: String
    public var authMode: T3AuthMode
    public var defaultRuntimeMode: T3RuntimeMode
    public var assistantWorkspaceTitle: String

    public init(
        id: UUID = UUID(),
        name: String,
        baseURLString: String,
        authMode: T3AuthMode = .oauth,
        defaultRuntimeMode: T3RuntimeMode = .approvalRequired,
        assistantWorkspaceTitle: String = "Assistant"
    ) {
        self.id = id
        self.name = name
        self.baseURLString = baseURLString
        self.authMode = authMode
        self.defaultRuntimeMode = defaultRuntimeMode
        self.assistantWorkspaceTitle = assistantWorkspaceTitle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        baseURLString = try c.decode(String.self, forKey: .baseURLString)
        authMode = try c.decodeIfPresent(T3AuthMode.self, forKey: .authMode) ?? .oauth
        defaultRuntimeMode = try c.decodeIfPresent(T3RuntimeMode.self, forKey: .defaultRuntimeMode) ?? .approvalRequired
        assistantWorkspaceTitle = try c.decodeIfPresent(String.self, forKey: .assistantWorkspaceTitle) ?? "Assistant"
    }

    /// Normalized MCP endpoint URL (e.g. `http://workstation:3773/mcp`).
    public var mcpURL: URL? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else {
            return nil
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/mcp"
        }
        return components.url
    }

    public func hasSameOrigin(as other: T3InstanceConfig) -> Bool {
        guard let a = mcpURL, let b = other.mcpURL else { return false }
        let scheme = a.scheme?.lowercased()
        let port = scheme == "https" ? 443 : 80
        return scheme == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? port) == (b.port ?? port)
    }

    /// Base server origin URL without `/mcp` (e.g. `http://workstation:3773`).
    public var serverBaseURL: URL? {
        guard let url = mcpURL, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// True when the configured URL sends traffic over plain HTTP to a non-local (public) host.
    public var usesCleartextPublicTransport: Bool {
        mcpURL.map(EndpointSecurity.isCleartextPublicURL) ?? false
    }
}

public enum EndpointSecurity {
    /// Returns true when the host is loopback, an IP literal, a single-label hostname (e.g. `workstation`),
    /// an mDNS `.local` name, or a Tailscale `*.ts.net` name.
    public static func isLocalOrPrivateHost(_ host: String) -> Bool {
        let stripped = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let lowered = stripped.lowercased()
        guard !lowered.isEmpty else { return false }
        if lowered == "localhost" || lowered.hasSuffix(".localhost") { return true }
        if lowered.hasSuffix(".local") || lowered == "ts.net" || lowered.hasSuffix(".ts.net") { return true }
        if !lowered.contains(".") { return true }
        if lowered.contains(":") { return true } // IPv6 literal
        let octets = lowered.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4 && octets.allSatisfy({ UInt8($0) != nil }) {
            return true
        }
        return false
    }

    /// Allows HTTPS anywhere, and plain HTTP only for local or private-overlay hosts.
    public static func isTransportSafe(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        if scheme == "http" { return isLocalOrPrivateHost(host) }
        return false
    }

    /// True when a URL uses plain HTTP to a public (non-local) host.
    public static func isCleartextPublicURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return !isLocalOrPrivateHost(host)
    }

    /// Compares scheme, host (case-insensitive), and effective port.
    public static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let ls = lhs.scheme?.lowercased(), let rs = rhs.scheme?.lowercased(), ls == rs,
              let lh = lhs.host?.lowercased(), let rh = rhs.host?.lowercased(), lh == rh else {
            return false
        }
        let lp = lhs.port ?? (ls == "https" ? 443 : (ls == "http" ? 80 : -1))
        let rp = rhs.port ?? (rs == "https" ? 443 : (rs == "http" ? 80 : -1))
        return lp == rp
    }
}

public struct T3Project: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let workspaceRoot: String?

    public init(id: String, title: String, workspaceRoot: String? = nil) {
        self.id = id
        self.title = title
        self.workspaceRoot = workspaceRoot
    }
}

public struct T3ThreadSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let status: String?
    public let projectId: String?
    public var updatedAt: String?
    public let branch: String?
    /// Explicit settled status when reported by the host (`nil` when omitted).
    public var settledState: Bool?
    public var settled: Bool {
        get { settledState ?? false }
        set { settledState = newValue }
    }
    public var settledAt: String?
    /// Explicit archived status when reported by the host (`nil` when omitted).
    public var archivedState: Bool?
    public var archived: Bool {
        get { archivedState ?? false }
        set { archivedState = newValue }
    }
    public var archivedAt: String?
    /// Explicit snoozed status when reported by the host (`nil` when omitted).
    public var snoozedState: Bool?
    /// Optional ISO-8601 timestamp until which the thread is snoozed.
    public var snoozedUntil: String?
    public var pinned: Bool
    public let itemCount: Int?
    public let latestRunId: String?
    public let pendingRequestCount: Int?
    /// T3 can signal a pending decision on a list row without returning a count.
    public let waitingForInput: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, title, status, projectId, updatedAt, branch
        case settledState = "settled"
        case settledAt
        case archivedState = "archived"
        case archivedAt
        case snoozedState = "snoozed"
        case snoozedUntil
        case pinned, itemCount, latestRunId, pendingRequestCount, waitingForInput
    }

    public init(
        id: String,
        title: String,
        status: String? = nil,
        projectId: String? = nil,
        updatedAt: String? = nil,
        branch: String? = nil,
        settled: Bool? = nil,
        settledAt: String? = nil,
        archived: Bool? = nil,
        archivedAt: String? = nil,
        snoozed: Bool? = nil,
        snoozedUntil: String? = nil,
        pinned: Bool = false,
        itemCount: Int? = nil,
        latestRunId: String? = nil,
        pendingRequestCount: Int? = nil,
        waitingForInput: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.projectId = projectId
        self.updatedAt = updatedAt
        self.branch = branch
        self.settledState = settled
        self.settledAt = settledAt
        self.archivedState = archived
        self.archivedAt = archivedAt
        self.snoozedState = snoozed
        self.snoozedUntil = snoozedUntil
        self.pinned = pinned
        self.itemCount = itemCount
        self.latestRunId = latestRunId
        self.pendingRequestCount = pendingRequestCount
        self.waitingForInput = waitingForInput
    }

    /// Builds a verified linked-thread snapshot only when the summary belongs to
    /// `expectedProjectId` and carries explicit `settled` or `archived: true` metadata.
    /// Missing status fields return `nil` instead of assuming `settled == false`.
    public func linkedThreadSnapshot(verifyingProjectId expectedProjectId: String) -> RoutineTaskLinkedThreadSnapshot? {
        guard projectId == expectedProjectId, settledState != nil || archived else { return nil }
        return RoutineTaskLinkedThreadSnapshot(
            projectId: expectedProjectId, threadId: id, settled: settled,
            settledAt: settledAt, archived: archived, status: status, updatedAt: updatedAt,
            pendingRequestCount: pendingRequestCount, waitingForInput: waitingForInput
        )
    }

    public var isActive: Bool {
        guard let status = status?.lowercased() else { return false }
        return ["preparing", "queued", "starting", "running"].contains(status)
    }

    public var isTerminalOrWaiting: Bool {
        guard let status = status?.lowercased() else { return false }
        return ["completed", "waiting", "idle", "interrupted", "failed", "cancelled"].contains(status)
    }

    /// True when the thread is indefinitely snoozed (`snoozedState == true` without an expired
    /// `snoozedUntil`) or has a valid ISO-8601 `snoozedUntil` timestamp strictly after `date`.
    /// Explicitly false when `snoozedState == false` or when `snoozedUntil` is invalid/expired.
    public func isSnoozed(at date: Date = Date()) -> Bool {
        if snoozedState == false {
            return false
        }
        if let raw = snoozedUntil?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard case .timestamp(let until) = RoutineTaskDueDate.parse(raw) else {
                return false
            }
            return until > date
        }
        return snoozedState == true
    }

    public var isSnoozed: Bool {
        isSnoozed(at: Date())
    }

    public var needsAction: Bool {
        !settled && (waitingForInput == true || (pendingRequestCount ?? 0) > 0
            || ["waiting", "failed"].contains(status?.lowercased() ?? ""))
    }

    /// Passive completed threads that are currently snoozed stay out of Needs Attention until the
    /// snooze expires; threads actively waiting for input or failed still require action unless settled.
    public func needsAttention(at date: Date = Date()) -> Bool {
        needsAction || (!settled && !isSnoozed(at: date) && status?.lowercased() == "completed")
    }

    public var needsAttention: Bool {
        needsAttention(at: Date())
    }

    public var isDailyStream: Bool {
        DailyStreamNaming.isDailyStreamTitle(title)
    }

    public var isTodayDailyStream: Bool {
        title == DailyStreamNaming.todayTitle()
    }
}

/// Deterministic daily stream naming shared across iPhone, iPad, and Apple Watch
/// so every device automatically converges on the same continuous daily Vela conversation.
public enum DailyStreamNaming {
    public static let prefix = "Vela · "

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, MMM d"
        return f
    }()

    public static func todayTitle(for date: Date = Date()) -> String {
        "\(prefix)\(formatter.string(from: date))"
    }

    public static func isDailyStreamTitle(_ title: String) -> Bool {
        title.hasPrefix(prefix)
    }
}

public enum T3ThreadOrganizeAction: String, Sendable {
    case pin
    case unpin
    case settle
    case unsettle
    case archive
    case unarchive
    case markUnread = "mark_unread"
}

public enum T3ThreadOrganizeResult: Equatable, Sendable {
    case confirmed(T3ThreadSummary)
    case failed(String)

    public var isConfirmed: Bool {
        if case .confirmed = self { return true }
        return false
    }

    public var confirmedThread: T3ThreadSummary? {
        if case .confirmed(let summary) = self { return summary }
        return nil
    }

    public var errorMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

public struct T3RoutineSchedule: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable, Identifiable {
        case fixedTime = "fixed_time"
        case interval = "interval"
        case once = "once"
        case webhook = "webhook"
        case unknown

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .unknown
        }

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .fixedTime: return "Daily / Weekly"
            case .interval: return "Repeating Interval"
            case .once: return "One-Time"
            case .webhook: return "Webhook"
            case .unknown: return "Unknown trigger"
            }
        }
    }

    public var type: Kind
    public var timeOfDay: String?
    public var weekdays: [Int]?
    public var everyMs: Int?
    public var runAt: String?
    public var timeZone: String?

    public init(
        type: Kind,
        timeOfDay: String? = nil,
        weekdays: [Int]? = nil,
        everyMs: Int? = nil,
        runAt: String? = nil,
        timeZone: String? = nil
    ) {
        self.type = type
        self.timeOfDay = timeOfDay
        self.weekdays = weekdays
        self.everyMs = everyMs
        self.runAt = runAt
        self.timeZone = timeZone
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        if let date = try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
            return date
        }
        return try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false))
    }

    /// A fixed-time trigger stores a wall clock, not a local instant. Use a
    /// neutral calendar so a DST gap on this device cannot shift the hour.
    public static let clockCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    public static func clockTime(hour: Int, minute: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(hour * 3600 + minute * 60))
    }

    public var fixedTimeDate: Date? {
        guard type == .fixedTime, let timeOfDay else { return nil }
        let parts = timeOfDay.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let hour = Int(parts[0]), (0..<24).contains(hour),
              let minute = Int(parts[1]), (0..<60).contains(minute) else { return nil }
        return Self.clockTime(hour: hour, minute: minute)
    }

    /// The scheduler numbers Sunday as 0 regardless of the device's first weekday.
    public static func orderedWeekdays(calendar: Calendar = .current) -> [Int] {
        let first = calendar.firstWeekday - 1
        return (0..<7).map { (first + $0) % 7 }
    }

    public static func weekdaySummary(
        _ days: Set<Int>,
        language: VoiceLanguage = .englishUS,
        calendar: Calendar = .current
    ) -> String {
        if days.isEmpty { return CoreL10n.string("Select at least one day", language: language) }
        if days.count == 7 { return CoreL10n.string("Every day", language: language) }
        if days == [1, 2, 3, 4, 5] { return CoreL10n.string("Weekdays", language: language) }
        if days == [0, 6] { return CoreL10n.string("Weekends", language: language) }
        let names = language == .estonian ? ["P", "E", "T", "K", "N", "R", "L"] : calendar.shortStandaloneWeekdaySymbols
        return orderedWeekdays(calendar: calendar)
            .filter(days.contains)
            .compactMap { $0 >= 0 && $0 < names.count ? names[$0] : nil }
            .joined(separator: ", ")
    }

    public func formattedSummary(
        language: VoiceLanguage = .englishUS,
        calendar: Calendar = .current,
        separator: String = " · ",
        localizeClockTime: Bool = true
    ) -> String {
        switch type {
        case .fixedTime:
            guard let time = timeOfDay, !time.isEmpty else {
                return CoreL10n.string("Time unknown", language: language)
            }
            let formattedTime: String
            if language != .estonian, localizeClockTime, let date = fixedTimeDate {
                let style = Date.FormatStyle(date: .omitted, time: .shortened, timeZone: Self.clockCalendar.timeZone)
                formattedTime = date.formatted(style)
            } else {
                formattedTime = time
            }
            let days = Set(weekdays ?? [])
            let dayLabel: String
            if days.isEmpty || days.count == 7 {
                dayLabel = CoreL10n.string("Every day", language: language)
            } else {
                dayLabel = Self.weekdaySummary(days, language: language, calendar: calendar)
            }
            return "\(dayLabel)\(separator)\(formattedTime)"
        case .interval:
            guard let ms = everyMs, ms > 0 else {
                return CoreL10n.string("Interval unknown", language: language)
            }
            if ms % 60_000 != 0 {
                let secs = "\(Double(ms) / 1000)"
                return CoreL10n.string("Every \(secs) seconds", language: language)
            }
            let mins = max(1, ms / 60_000)
            if mins % 60 == 0 {
                let hrs = mins / 60
                return hrs == 1
                    ? CoreL10n.string("Every hour", language: language)
                    : CoreL10n.string("Every \(hrs) hours", language: language)
            }
            return CoreL10n.string("Every \(mins) min", language: language)
        case .once:
            guard let raw = runAt, !raw.isEmpty,
                  let date = Self.parseISO8601(raw) else {
                return CoreL10n.string("One-time", language: language)
            }
            let formatted = date.formatted(
                Date.FormatStyle(date: .abbreviated, time: .shortened)
                    .locale(language == .estonian ? Locale(identifier: "et_EE") : .current)
            )
            return CoreL10n.string("Once · \(formatted)", language: language)
        case .webhook:
            return CoreL10n.string("Webhook", language: language)
        case .unknown:
            return CoreL10n.string("Unknown trigger", language: language)
        }
    }

    public var humanReadableSummary: String {
        formattedSummary(language: .englishUS, separator: " at ", localizeClockTime: false)
    }

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = ["type": type.rawValue]
        switch type {
        case .fixedTime:
            if let timeOfDay { dict["timeOfDay"] = timeOfDay }
            if let weekdays, !weekdays.isEmpty { dict["weekdays"] = weekdays }
        case .interval:
            dict["everyMs"] = max(60_000, everyMs ?? 3_600_000)
        case .once:
            if let runAt { dict["runAt"] = runAt }
        case .webhook, .unknown:
            break
        }
        return dict
    }
}

public struct T3ScheduledRoutine: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var prompt: String?
    public var enabledState: Bool?
    public var enabled: Bool {
        get { enabledState ?? false }
        set { enabledState = newValue }
    }
    public var freshSession: Bool?
    public var boundThreadId: String?
    public var blockedByPolicy: String?
    public var lastRunStatus: String?
    public var timeZone: String? { schedule.timeZone }

    private enum CodingKeys: String, CodingKey {
        case id, title, prompt, schedule, nextRunAt, lastRunAt, projectId, boundThreadId, blockedByPolicy, lastRunStatus, freshSession
        case enabledState = "enabled"
    }

    public var schedule: T3RoutineSchedule
    public var nextRunAt: String?
    public var lastRunAt: String?
    public var projectId: String?

    public init(
        id: String,
        title: String,
        prompt: String?,
        enabled: Bool?,
        schedule: T3RoutineSchedule,
        nextRunAt: String? = nil,
        lastRunAt: String? = nil,
        projectId: String? = nil,
        boundThreadId: String? = nil,
        blockedByPolicy: String? = nil,
        lastRunStatus: String? = nil,
        freshSession: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.enabledState = enabled
        self.boundThreadId = boundThreadId
        self.blockedByPolicy = blockedByPolicy
        self.lastRunStatus = lastRunStatus
        self.freshSession = freshSession
        self.schedule = schedule
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.projectId = projectId
    }
}

/// Confirms a scheduler start. The outcome must be read from the host separately.
public struct T3ScheduledRunReceipt: Equatable, Sendable {
    public let taskId: String
    public let threadId: String
}

public struct T3ThreadMessage: Codable, Equatable, Sendable {
    public let itemId: String?
    public let role: String
    public let text: String
    public let createdAt: String?
    public let position: Int?
    public let runId: String?
    public let nextTextOffset: Int?
    public let textTruncated: Bool?
    public let attachmentNames: [String]?

    public var isTruncated: Bool { nextTextOffset != nil || textTruncated == true }

    public var isAssistant: Bool {
        let type = role.lowercased()
        return type.contains("assistant") || type.contains("agent") || type.contains("model")
    }

    public init(itemId: String? = nil, role: String, text: String, createdAt: String? = nil,
                position: Int? = nil, runId: String? = nil, nextTextOffset: Int? = nil, textTruncated: Bool? = nil,
                attachmentNames: [String]? = nil) {
        self.itemId = itemId
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.position = position
        self.runId = runId
        self.nextTextOffset = nextTextOffset
        self.textTruncated = textTruncated
        self.attachmentNames = attachmentNames
    }
}

public struct T3ThreadDetail: Codable, Equatable, Sendable {
    public let threadId: String
    public let title: String?
    public let status: String?
    public let latestRunId: String?
    public let providerInstanceId: String?
    public let model: String?
    public var messages: [T3ThreadMessage]
    public var earlierPosition: Int?
    public var hasMore: Bool?
    public var activeRunId: String?
    public var runStatuses: [String: String]?
    public var runOrdinals: [String: Int]?
    public var itemCount: Int?
    public var pendingRequestCount: Int?
    public var pendingQuestionRequestIds: [String]?
    public var pendingWorkCount: Int?
    public let projectId: String?
    public var updatedAt: String?
    public var branch: String?
    public var settled: Bool?
    public var settledAt: String?
    public var archived: Bool?
    public var archivedAt: String?
    public var snoozed: Bool?
    public var snoozedUntil: String?
    public var pinned: Bool?

    public init(
        threadId: String,
        title: String?,
        status: String?,
        latestRunId: String? = nil,
        providerInstanceId: String? = nil,
        model: String? = nil,
        messages: [T3ThreadMessage],
        earlierPosition: Int? = nil,
        projectId: String? = nil,
        updatedAt: String? = nil,
        branch: String? = nil,
        settled: Bool? = nil,
        settledAt: String? = nil,
        archived: Bool? = nil,
        archivedAt: String? = nil,
        snoozed: Bool? = nil,
        snoozedUntil: String? = nil,
        pinned: Bool? = nil
    ) {
        self.threadId = threadId
        self.title = title
        self.status = status
        self.latestRunId = latestRunId
        self.providerInstanceId = providerInstanceId
        self.model = model
        self.messages = messages
        self.earlierPosition = earlierPosition
        self.projectId = projectId
        self.updatedAt = updatedAt
        self.branch = branch
        self.settled = settled
        self.settledAt = settledAt
        self.archived = archived
        self.archivedAt = archivedAt
        self.snoozed = snoozed
        self.snoozedUntil = snoozedUntil
        self.pinned = pinned
    }

    public var threadSummary: T3ThreadSummary {
        T3ThreadSummary(
            id: threadId,
            title: title ?? threadId,
            status: status,
            projectId: projectId,
            updatedAt: updatedAt,
            branch: branch,
            settled: settled,
            settledAt: settledAt,
            archived: archived,
            archivedAt: archivedAt,
            snoozed: snoozed,
            snoozedUntil: snoozedUntil,
            pinned: pinned ?? false,
            itemCount: itemCount,
            latestRunId: latestRunId,
            pendingRequestCount: pendingRequestCount
        )
    }

    /// Builds a verified linked-thread snapshot only when `projectId` matches
    /// `expectedProjectId` and explicit `settled` or `archived: true` metadata is present.
    public func linkedThreadSnapshot(verifyingProjectId expectedProjectId: String) -> RoutineTaskLinkedThreadSnapshot? {
        threadSummary.linkedThreadSnapshot(verifyingProjectId: expectedProjectId)
    }
}

public struct T3EffortOption: Codable, Equatable, Sendable {
    public let optionId: String
    public let values: [String]
    public let defaultValue: String?

    public init(optionId: String, values: [String], defaultValue: String? = nil) {
        self.optionId = optionId
        self.values = values
        self.defaultValue = defaultValue
    }
}

public struct T3ModelCapability: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let effortOption: T3EffortOption?
    public let isFavorite: Bool

    public init(id: String, label: String, effortOption: T3EffortOption? = nil, isFavorite: Bool = false) {
        self.id = id
        self.label = label
        self.effortOption = effortOption
        self.isFavorite = isFavorite
    }
}

public struct T3ProviderCapability: Codable, Identifiable, Equatable, Sendable {
    public var id: String { providerInstanceId }
    public let providerInstanceId: String
    public let driverKind: String
    public let displayName: String
    public let models: [T3ModelCapability]

    public init(
        providerInstanceId: String,
        driverKind: String,
        displayName: String,
        models: [T3ModelCapability]
    ) {
        self.providerInstanceId = providerInstanceId
        self.driverKind = driverKind
        self.displayName = displayName
        self.models = models
    }
}

public struct T3ModelSelection: Codable, Equatable, Sendable {
    public var provider: String
    public var instanceId: String
    public var model: String
    public var effortOptionId: String?
    public var effortValue: String?

    public init(
        provider: String,
        instanceId: String,
        model: String,
        effortOptionId: String? = nil,
        effortValue: String? = nil
    ) {
        self.provider = provider
        self.instanceId = instanceId
        self.model = model
        self.effortOptionId = effortOptionId
        self.effortValue = effortValue
    }

    public func toMCPDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "provider": provider,
            "instanceId": instanceId,
            "model": model
        ]
        if let effortOptionId, !effortOptionId.isEmpty, let effortValue, !effortValue.isEmpty {
            dict["options"] = [effortOptionId: effortValue]
        }
        return dict
    }
}

public enum VoiceLanguage: String, Codable, CaseIterable, Sendable, Identifiable {
    case englishUS = "en-US"
    case englishGB = "en-GB"
    case estonian = "et-EE"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .englishUS: return "English (US)"
        case .englishGB: return "English (UK)"
        case .estonian: return "Estonian (Eesti)"
        }
    }

    public var shortCode: String {
        switch self {
        case .englishUS, .englishGB: return "EN"
        case .estonian: return "ET"
        }
    }

    public var isoLanguageCode: String {
        switch self {
        case .englishUS, .englishGB: return "en"
        case .estonian: return "et"
        }
    }
}

public enum STTEngineChoice: String, Codable, CaseIterable, Sendable, Identifiable {
    case openAI = "openai"
    case appleSystem = "apple"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .appleSystem: return "Apple"
        }
    }
}

public enum TTSEngineChoice: String, Codable, CaseIterable, Sendable, Identifiable {
    case openAI = "openai"
    case appleSystem = "apple"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .appleSystem: return "Apple"
        }
    }
}

public enum OpenAIVoice: String, Codable, CaseIterable, Sendable, Identifiable {
    case cedar
    case marin
    case coral
    case ash
    case ballad
    case alloy
    case echo
    case fable
    case nova
    case onyx
    case sage
    case shimmer
    case verse

    public var id: String { rawValue }

    public var displayName: String {
        rawValue.capitalized
    }
}

public struct VoiceAppSettings: Codable, Equatable, Sendable {
    public var language: VoiceLanguage
    public var autoStartListening: Bool
    public var silenceTimeoutSeconds: Double
    public var sttEngine: STTEngineChoice
    public var ttsEngine: TTSEngineChoice
    public var openAIVoice: String
    public var openAIBaseURL: String
    public var pollIntervalSeconds: Double
    public var defaultModelSelection: T3ModelSelection?
    public var autoSettleRoutineThreads: Bool

    public init(
        language: VoiceLanguage = .englishUS,
        autoStartListening: Bool = false,
        silenceTimeoutSeconds: Double = 1.6,
        sttEngine: STTEngineChoice = .openAI,
        ttsEngine: TTSEngineChoice = .openAI,
        openAIVoice: String = OpenAIVoice.cedar.rawValue,
        openAIBaseURL: String = "https://api.openai.com/v1",
        pollIntervalSeconds: Double = 5.0,
        defaultModelSelection: T3ModelSelection? = nil,
        autoSettleRoutineThreads: Bool = false
    ) {
        self.language = language
        self.autoStartListening = autoStartListening
        self.silenceTimeoutSeconds = silenceTimeoutSeconds
        self.sttEngine = sttEngine
        self.ttsEngine = ttsEngine
        self.openAIVoice = openAIVoice
        self.openAIBaseURL = openAIBaseURL
        self.pollIntervalSeconds = pollIntervalSeconds
        self.defaultModelSelection = defaultModelSelection
        self.autoSettleRoutineThreads = autoSettleRoutineThreads
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        language = try c.decodeIfPresent(VoiceLanguage.self, forKey: .language) ?? .englishUS
        autoStartListening = try c.decodeIfPresent(Bool.self, forKey: .autoStartListening) ?? false
        silenceTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .silenceTimeoutSeconds) ?? 1.6
        sttEngine = try c.decodeIfPresent(STTEngineChoice.self, forKey: .sttEngine) ?? .openAI
        ttsEngine = try c.decodeIfPresent(TTSEngineChoice.self, forKey: .ttsEngine) ?? .openAI
        openAIVoice = try c.decodeIfPresent(String.self, forKey: .openAIVoice) ?? OpenAIVoice.cedar.rawValue
        openAIBaseURL = try c.decodeIfPresent(String.self, forKey: .openAIBaseURL) ?? "https://api.openai.com/v1"
        pollIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .pollIntervalSeconds) ?? 5.0
        defaultModelSelection = try c.decodeIfPresent(T3ModelSelection.self, forKey: .defaultModelSelection)
        autoSettleRoutineThreads = try c.decodeIfPresent(Bool.self, forKey: .autoSettleRoutineThreads) ?? false
    }
}

public struct VoiceTurnRecord: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable {
        case user
        case assistant
        case agentUpdate
        case system
    }

    public let id: UUID
    public let role: Role
    public let text: String
    public let instanceName: String?
    public let threadTitle: String?
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        instanceName: String? = nil,
        threadTitle: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.instanceName = instanceName
        self.threadTitle = threadTitle
        self.timestamp = timestamp
    }
}

public struct WatchedThread: Identifiable, Equatable, Sendable {
    public var id: String { "\(instanceId.uuidString)::\(threadId.utf8.count):\(threadId)::\(expectedRunId ?? "")" }
    public let instanceId: UUID
    public let instanceName: String
    public let threadId: String
    public var title: String
    public var lastKnownStatus: String?
    public var lastAnnouncedMessageCount: Int
    public var lastAnnouncedItemId: String?
    public var lastAnnouncedAssistantText: String?
    public var baselineRunId: String?
    public var expectedRunId: String?
    public var awaitingNewReply: Bool

    public init(
        instanceId: UUID,
        instanceName: String,
        threadId: String,
        title: String,
        lastKnownStatus: String? = nil,
        lastAnnouncedMessageCount: Int = 0,
        lastAnnouncedItemId: String? = nil,
        lastAnnouncedAssistantText: String? = nil,
        baselineRunId: String? = nil,
        expectedRunId: String? = nil,
        awaitingNewReply: Bool = true
    ) {
        self.instanceId = instanceId
        self.instanceName = instanceName
        self.threadId = threadId
        self.title = title
        self.lastKnownStatus = lastKnownStatus
        self.lastAnnouncedMessageCount = lastAnnouncedMessageCount
        self.lastAnnouncedItemId = lastAnnouncedItemId
        self.lastAnnouncedAssistantText = lastAnnouncedAssistantText
        self.baselineRunId = baselineRunId
        self.expectedRunId = expectedRunId
        self.awaitingNewReply = awaitingNewReply
    }
}
