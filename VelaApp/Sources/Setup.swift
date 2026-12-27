import Foundation
import VelaCore

enum AppPanel: String, Identifiable {
    case setup, connect, settings
    var id: String { rawValue }
}

enum WorkspaceCheck: Equatable {
    case signedOut, checking, unavailable, denied, ambiguous, scratch, ready(String)

    var canChat: Bool {
        switch self {
        case .ready, .scratch: return true
        default: return false
        }
    }

    var hasWorkspace: Bool {
        if case .ready = self { return true }
        return false
    }

    static func match(_ title: String, in projects: [T3Project]) -> Self {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = projects.filter { !$0.title.isEmpty && $0.title.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count <= 1 else { return .ambiguous }
        return matches.first.map { .ready($0.id) } ?? .scratch
    }

    static func failure(_ error: Error) -> Self {
        switch error {
        case T3MCPError.unauthorized, T3MCPError.httpError(401, _), T3MCPError.httpError(403, _),
             T3OAuthError.notAuthorized, T3OAuthError.sessionExpired, T3OAuthError.tokenExchangeFailed:
            return .denied
        default: return .unavailable
        }
    }

    func message(language: VoiceLanguage) -> String {
        switch self {
        case .signedOut:
            return L10n.string("Open the server settings to sign in.", language: language)
        case .checking:
            return L10n.string("Checking workspace…", language: language)
        case .unavailable:
            return L10n.string("Check the MCP address and your connection to the host network, then retry.", language: language)
        case .denied:
            return L10n.string("T3 denied access. Sign in again or check your bearer token.", language: language)
        case .ambiguous:
            return L10n.string("Several projects have this name. Choose a unique title or rename one in T3 Code.", language: language)
        case .scratch:
            return L10n.string("Connected. No matching project found. You can type in a scratch chat. For voice, tasks, and routines, enter the exact project title.", language: language)
        case .ready:
            return L10n.string("Workspace connected", language: language)
        }
    }
}
