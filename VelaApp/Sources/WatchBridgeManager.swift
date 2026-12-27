import Foundation
import VelaCore
import WatchConnectivity

/// iPhone-side WatchConnectivity bridge relaying voice audio and replies between Vela on Apple Watch
/// and the iPhone's Tailscale-connected T3 Code session + OpenAI speech stack.
@MainActor
public final class WatchBridgeManager: NSObject, WCSessionDelegate {
    public var onActivated: (@MainActor () -> Void)?
    public var onEnvelopeReceived: (@MainActor (WatchEnvelope) -> Void)?

    private nonisolated let reassembler = WatchEnvelopeReassembler()

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    public var isWatchReachable: Bool {
        session?.activationState == .activated && (session?.isReachable ?? false)
    }

    public func activate() {
        if let session {
            session.delegate = self
            session.activate()
        }
    }

    public func sendEnvelope(_ envelope: WatchEnvelope) {
        guard onEnvelopeReceived != nil, let session, session.activationState == .activated else { return }

        if envelope.header.kind == .syncState {
            publishApplicationContext(for: envelope, via: session)
            if session.isReachable {
                do {
                    let frames = try WatchEnvelopeCodec.encodeChunked(envelope)
                    if !frames.isEmpty {
                        sendFramesSequentially(frames, index: 0, envelope: envelope, via: session)
                    }
                } catch {
                    let ns = error as NSError
                    Log.watch.error("Failed to encode Watch syncState domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                }
            }
            return
        }

        if session.isReachable {
            do {
                let frames = try WatchEnvelopeCodec.encodeChunked(envelope)
                if !frames.isEmpty {
                    // Send real-time chunked message FIRST without racing applicationContext ahead of the audio.
                    sendFramesSequentially(frames, index: 0, envelope: envelope, via: session)
                    return
                }
            } catch {
                let ns = error as NSError
                Log.watch.error("Failed to encode Watch envelope kind=\(envelope.header.kind.rawValue, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
        }
        if envelope.header.kind == .reply {
            // Watch is asleep or temporarily unreachable: queue MP3 via transferFile + text in context.
            deliverReplyInBackground(envelope, via: session)
        } else if envelope.header.kind == .error {
            publishApplicationContext(for: envelope, via: session)
        }
    }

    /// Publishes an envelope through application context (used for background expiration handoff)
    /// and also sends it over the live link when reachable.
    public func sendEnvelopeViaApplicationContext(_ envelope: WatchEnvelope) {
        guard onEnvelopeReceived != nil, let session, session.activationState == .activated else { return }
        publishApplicationContext(for: envelope, via: session)
        if session.isReachable {
            do {
                let frames = try WatchEnvelopeCodec.encodeChunked(envelope)
                if !frames.isEmpty {
                    sendFramesSequentially(frames, index: 0, envelope: envelope, via: session)
                }
            } catch {
                let ns = error as NSError
                Log.watch.error("Failed to encode Watch handoff frame domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
        }
    }

    public func syncState(language: VoiceLanguage, instanceName: String?, serverID: UUID?) {
        let header = WatchEnvelopeHeader(
            kind: .syncState,
            serverID: serverID,
            languageCode: language.rawValue,
            instanceName: instanceName
        )
        sendEnvelope(WatchEnvelope(header: header))
    }

    private func sendFramesSequentially(
        _ frames: [Data],
        index: Int,
        envelope: WatchEnvelope,
        via session: WCSession
    ) {
        guard index < frames.count else { return }
        guard session.isReachable else {
            if envelope.header.kind == .reply {
                deliverReplyInBackground(envelope, via: session)
            }
            return
        }
        session.sendMessageData(frames[index], replyHandler: { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let activeSession = self.session else { return }
                self.sendFramesSequentially(frames, index: index + 1, envelope: envelope, via: activeSession)
            }
        }, errorHandler: { [weak self] error in
            let ns = error as NSError
            let domain = ns.domain
            let code = ns.code
            Log.watch.warning("Watch sendMessageData failed kind=\(envelope.header.kind.rawValue, privacy: .public) chunk=\(index, privacy: .public)/\(frames.count, privacy: .public) domain=\(domain, privacy: .public) code=\(code, privacy: .public)")
            Task { @MainActor [weak self] in
                guard let self, let activeSession = self.session else { return }
                if envelope.header.kind == .reply {
                    self.deliverReplyInBackground(envelope, via: activeSession)
                } else if envelope.header.kind == .error {
                    self.publishApplicationContext(for: envelope, via: activeSession)
                }
            }
        })
    }

    private func deliverReplyInBackground(_ envelope: WatchEnvelope, via session: WCSession) {
        let meta = contextDictionary(for: envelope)
        if let audio = envelope.audioData, !audio.isEmpty {
            let ext = envelope.header.audioFormat ?? "mp3"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("vela-reply-\(envelope.header.requestId).\(ext)")
            do {
                try audio.write(to: url, options: .atomic)
                session.transferFile(url, metadata: meta)
                Log.watch.info("Queued Watch reply audio via transferFile bytes=\(audio.count, privacy: .public)")
                return
            } catch {
                let ns = error as NSError
                Log.watch.error("Failed to write temp Watch audio file domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            }
        }
        publishApplicationContext(for: envelope, via: session)
    }

    private func publishApplicationContext(for envelope: WatchEnvelope, via session: WCSession) {
        do {
            try session.updateApplicationContext(contextDictionary(for: envelope))
        } catch {
            let ns = error as NSError
            Log.watch.error("Watch updateApplicationContext failed kind=\(envelope.header.kind.rawValue, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
        }
    }

    private func contextDictionary(for envelope: WatchEnvelope) -> [String: Any] {
        var ctx: [String: Any] = [
            "kind": envelope.header.kind.rawValue,
            "requestId": envelope.header.requestId,
            "updatedAt": Date().timeIntervalSince1970
        ]
        if let id = envelope.header.serverID { ctx["serverID"] = id.uuidString }
        if let lang = envelope.header.languageCode { ctx["languageCode"] = lang }
        if let inst = envelope.header.instanceName { ctx["instanceName"] = inst }
        if let tid = envelope.header.threadId { ctx["threadId"] = tid }
        if let startsNew = envelope.header.startsNewThread { ctx["startsNewThread"] = startsNew }
        if let reply = envelope.header.replyText { ctx["replyText"] = reply }
        if let error = envelope.header.errorMessage { ctx["errorMessage"] = error }
        if let transcript = envelope.header.transcript { ctx["transcript"] = transcript }
        return ctx
    }

    // MARK: - WCSessionDelegate

    public nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        guard activationState == .activated else { return }
        Task { @MainActor [weak self] in self?.onActivated?() }
    }

    public nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
    }

    public nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    public nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    public nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        deliver(messageData)
    }

    public nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        replyHandler(Data())
        deliver(messageData)
    }

    public nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let rawKind = userInfo["kind"] as? String,
              let kind = WatchMessageKind(rawValue: rawKind) else { return }
        let header = WatchEnvelopeHeader(
            kind: kind,
            requestId: (userInfo["requestId"] as? String) ?? UUID().uuidString,
            languageCode: userInfo["languageCode"] as? String
        )
        let envelope = WatchEnvelope(header: header)
        Task { @MainActor [weak self] in
            self?.onEnvelopeReceived?(envelope)
        }
    }

    private nonisolated func deliver(_ data: Data) {
        do {
            guard let envelope = try reassembler.ingest(data) else { return }
            Task { @MainActor [weak self] in
                self?.onEnvelopeReceived?(envelope)
            }
        } catch {
            let ns = error as NSError
            Log.watch.error("Failed to decode incoming Watch frame bytes=\(data.count, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
        }
    }
}
