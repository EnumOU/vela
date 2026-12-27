import Foundation
import OSLog

/// Structured os.Logger diagnostics under the host app’s bundle identifier.
///
/// Privacy rules:
/// - Never log access tokens, refresh tokens, bearer tokens, API keys, prompts,
///   transcripts, or reply text.
/// - Mark server hosts and thread IDs `.private`.
/// - Mark HTTP status codes, JSON-RPC error codes, error domains/codes, and durations `.public`.
public enum Log {
    public static let subsystem = Bundle.main.bundleIdentifier ?? "org.example.vela"
    public static let mcp = Logger(subsystem: subsystem, category: "mcp")
    public static let oauth = Logger(subsystem: subsystem, category: "oauth")
    public static let voice = Logger(subsystem: subsystem, category: "voice")
    public static let watch = Logger(subsystem: subsystem, category: "watch")
    public static let storage = Logger(subsystem: subsystem, category: "storage")
}
