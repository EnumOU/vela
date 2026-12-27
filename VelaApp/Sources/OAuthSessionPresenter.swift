import AuthenticationServices
import Foundation
import Network
import os
import VelaCore
import UIKit

/// Temporary loopback HTTP server on `127.0.0.1:<port>` (RFC 8252) that receives
/// T3 Code's OAuth callback and immediately 302-redirects to `vela://oauth/callback?...`
/// so `ASWebAuthenticationSession` dismisses cleanly and returns the authorization code.
///
/// `@unchecked Sendable`: `listener` is exclusively mutated under `listenerLock` and all
/// `NWListener`/`NWConnection` operations run on `queue`.
final class LoopbackOAuthRedirector: @unchecked Sendable {
    private let listenerLock = OSAllocatedUnfairLock<NWListener?>(initialState: nil)
    private let queue = DispatchQueue(label: "\(Log.subsystem).oauth.loopback")
    private let callbackScheme: String

    init(callbackScheme: String = T3OAuthClient.defaultCallbackScheme) {
        self.callbackScheme = callbackScheme
    }

    func start() async throws -> String {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let previous = listenerLock.withLock { current -> NWListener? in
            let old = current
            current = listener
            return old
        }
        previous?.cancel()

        let scheme = self.callbackScheme
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection, callbackScheme: scheme)
        }

        let stream = AsyncThrowingStream<UInt16, Error> { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let port = listener?.port?.rawValue {
                        continuation.yield(port)
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: T3OAuthError.invalidServerURL)
                    }
                case .failed(let error):
                    continuation.finish(throwing: error)
                case .cancelled:
                    continuation.finish(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        var ports = stream.makeAsyncIterator()
        guard let port = try await ports.next() else { throw CancellationError() }
        return "http://127.0.0.1:\(port)/callback"
    }

    func stop() {
        let active = listenerLock.withLock { current -> NWListener? in
            let existing = current
            current = nil
            return existing
        }
        guard let active else { return }
        queue.async {
            active.cancel()
        }
    }

    private func handleConnection(_ connection: NWConnection, callbackScheme: String) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            guard let data, let requestText = String(data: data, encoding: .utf8),
                  let firstLine = requestText.components(separatedBy: "\r\n").first else {
                connection.cancel()
                return
            }

            // Parse "GET /callback?code=...&state=... HTTP/1.1"
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else {
                connection.cancel()
                return
            }
            let target = String(parts[1])
            let query: String
            if let qIndex = target.firstIndex(of: "?") {
                query = String(target[qIndex...])
            } else {
                query = ""
            }

            let redirectLocation = "\(callbackScheme)://oauth/callback\(query)"
            let response = [
                "HTTP/1.1 302 Found",
                "Location: \(redirectLocation)",
                "Content-Length: 0",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")

            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

/// Presents `ASWebAuthenticationSession` for T3 Code MCP OAuth 2.1 + PKCE authorization.
@MainActor
public final class OAuthSessionPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var currentSession: ASWebAuthenticationSession?

    public func authenticate(url: URL, callbackScheme: String = T3OAuthClient.defaultCallbackScheme) async throws -> URL {
        guard currentSession == nil else { throw T3OAuthError.discoveryFailed("Authentication is already open.") }
        let callbacks = AsyncThrowingStream<URL, Error> { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { url, error in
                if let error {
                    continuation.finish(throwing: error)
                } else if let url {
                    continuation.yield(url)
                    continuation.finish()
                } else {
                    continuation.finish(throwing: T3OAuthError.missingAuthorizationCode)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.currentSession = session
            if !session.start() {
                continuation.finish(throwing: T3OAuthError.discoveryFailed("Could not start authentication."))
            }
        }
        defer {
            currentSession?.cancel()
            currentSession = nil
        }
        var iterator = callbacks.makeAsyncIterator()
        guard let url = try await iterator.next() else { throw CancellationError() }
        return url
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}
