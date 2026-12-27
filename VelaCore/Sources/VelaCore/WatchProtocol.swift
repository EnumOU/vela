import Foundation
import os

/// Message kinds exchanged between Vela on Apple Watch and Vela on iPhone over WatchConnectivity.
public enum WatchMessageKind: String, Codable, Sendable {
    case voiceAudio
    case status
    case reply
    case error
    case syncState
    case newThread
    case setLanguage
}

/// Compact JSON header packed ahead of optional binary audio (WAV or MP3) inside a WatchConnectivity binary envelope.
public struct WatchEnvelopeHeader: Codable, Equatable, Sendable {
    public var kind: WatchMessageKind
    public var requestId: String
    public var threadId: String?
    public var serverID: UUID?
    public var startsNewThread: Bool?
    public var languageCode: String?
    public var transcript: String?
    public var replyText: String?
    public var statusText: String?
    public var instanceName: String?
    public var errorMessage: String?
    public var audioFormat: String? // "wav" or "mp3"
    public var chunkIndex: Int?
    public var chunkCount: Int?

    /// A delayed delivery can arrive via either the live link or background transfer.
    public func belongsToRequest(_ activeRequestId: String?, server: UUID?) -> Bool {
        guard activeRequestId == requestId else { return false }
        return serverID == nil || server == nil || serverID == server
    }

    public init(
        kind: WatchMessageKind,
        requestId: String = UUID().uuidString,
        threadId: String? = nil,
        serverID: UUID? = nil,
        startsNewThread: Bool? = nil,
        languageCode: String? = nil,
        transcript: String? = nil,
        replyText: String? = nil,
        statusText: String? = nil,
        instanceName: String? = nil,
        errorMessage: String? = nil,
        audioFormat: String? = nil,
        chunkIndex: Int? = nil,
        chunkCount: Int? = nil
    ) {
        self.kind = kind
        self.requestId = requestId
        self.threadId = threadId
        self.serverID = serverID
        self.startsNewThread = startsNewThread
        self.languageCode = languageCode
        self.transcript = transcript
        self.replyText = replyText
        self.statusText = statusText
        self.instanceName = instanceName
        self.errorMessage = errorMessage
        self.audioFormat = audioFormat
        self.chunkIndex = chunkIndex
        self.chunkCount = chunkCount
    }
}

public struct WatchEnvelope: Equatable, Sendable {
    public var header: WatchEnvelopeHeader
    public var audioData: Data?

    public init(header: WatchEnvelopeHeader, audioData: Data? = nil) {
        self.header = header
        self.audioData = audioData
    }
}

/// Binary framing for WatchConnectivity `sendMessageData`:
/// `[UInt32 big-endian headerLength][UTF-8 JSON header][optional raw audio bytes]`
/// Automatically supports chunking payloads safely below WatchConnectivity's 64 KB ceiling.
public enum WatchEnvelopeCodec {
    /// Conservative slice size well under WatchConnectivity's 65,536-byte `sendMessageData` limit.
    public static let defaultMaxAudioSliceBytes = 36_000

    public enum CodecError: Error, LocalizedError {
        case truncatedData
        case invalidHeaderLength

        public var errorDescription: String? {
            localizedDescription(for: CoreL10n.preferredLanguage)
        }

        public func localizedDescription(for language: VoiceLanguage) -> String {
            switch self {
            case .truncatedData:
                return CoreL10n.string("Watch envelope data is truncated.", language: language)
            case .invalidHeaderLength:
                return CoreL10n.string("Watch envelope header length is invalid.", language: language)
            }
        }
    }

    public static func encode(_ envelope: WatchEnvelope) throws -> Data {
        let headerBytes = try JSONEncoder().encode(envelope.header)
        var lengthBE = UInt32(headerBytes.count).bigEndian
        var out = Data(capacity: 4 + headerBytes.count + (envelope.audioData?.count ?? 0))
        withUnsafeBytes(of: &lengthBE) { out.append(contentsOf: $0) }
        out.append(headerBytes)
        if let audio = envelope.audioData, !audio.isEmpty {
            out.append(audio)
        }
        return out
    }

    /// Splits large audio envelopes into sequential frames each safely under WatchConnectivity's 64 KB cap.
    public static func encodeChunked(
        _ envelope: WatchEnvelope,
        maxAudioSliceBytes: Int = defaultMaxAudioSliceBytes
    ) throws -> [Data] {
        guard let audio = envelope.audioData, audio.count > maxAudioSliceBytes else {
            return [try encode(envelope)]
        }

        let sliceSize = max(1024, maxAudioSliceBytes)
        let totalChunks = (audio.count + sliceSize - 1) / sliceSize
        var frames: [Data] = []
        frames.reserveCapacity(totalChunks)

        for idx in 0..<totalChunks {
            let start = idx * sliceSize
            let end = min(audio.count, start + sliceSize)
            let slice = audio.subdata(in: start..<end)

            var chunkHeader: WatchEnvelopeHeader
            if idx == 0 {
                chunkHeader = envelope.header
            } else {
                // Keep subsequent chunk headers tiny to maximize audio payload efficiency
                chunkHeader = WatchEnvelopeHeader(
                    kind: envelope.header.kind,
                    requestId: envelope.header.requestId,
                    audioFormat: envelope.header.audioFormat
                )
            }
            chunkHeader.chunkIndex = idx
            chunkHeader.chunkCount = totalChunks
            frames.append(try encode(WatchEnvelope(header: chunkHeader, audioData: slice)))
        }
        return frames
    }

    public static func decode(_ data: Data) throws -> WatchEnvelope {
        guard data.count >= 4 else { throw CodecError.truncatedData }
        var lengthBE: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &lengthBE) { dest in
            data.copyBytes(to: dest, from: 0..<4)
        }
        let headerLength = Int(UInt32(bigEndian: lengthBE))
        guard headerLength > 0, data.count >= 4 + headerLength else {
            throw CodecError.invalidHeaderLength
        }
        let headerSlice = data.subdata(in: 4..<(4 + headerLength))
        let header = try JSONDecoder().decode(WatchEnvelopeHeader.self, from: headerSlice)
        let audioSlice: Data? = data.count > 4 + headerLength
            ? data.subdata(in: (4 + headerLength)..<data.count)
            : nil
        return WatchEnvelope(header: header, audioData: audioSlice)
    }
}

/// Stateful reassembler for chunked WatchConnectivity envelopes.
public final class WatchEnvelopeReassembler: Sendable {
    private struct Partial: Sendable {
        var baseHeader: WatchEnvelopeHeader?
        var expectedCount: Int
        var chunks: [Int: Data]
        var createdAt: Date
    }

    private let partials = OSAllocatedUnfairLock<[String: Partial]>(initialState: [:])

    public init() {}

    /// Feeds one raw `sendMessageData` frame. Returns a complete `WatchEnvelope` once all chunks have arrived.
    public func ingest(_ data: Data) throws -> WatchEnvelope? {
        let frame = try WatchEnvelopeCodec.decode(data)
        guard let count = frame.header.chunkCount, count > 1,
              let index = frame.header.chunkIndex, index >= 0, index < count else {
            return frame
        }

        let key = "\(frame.header.kind.rawValue):\(frame.header.requestId)"
        let now = Date()

        return partials.withLock { store in
            // Prune stale incomplete transfers older than 60 seconds
            store = store.filter { now.timeIntervalSince($0.value.createdAt) < 60 }

            var entry = store[key] ?? Partial(
                baseHeader: nil,
                expectedCount: count,
                chunks: [:],
                createdAt: now
            )
            if index == 0 {
                entry.baseHeader = frame.header
            }
            entry.chunks[index] = frame.audioData ?? Data()
            store[key] = entry

            guard entry.chunks.count == entry.expectedCount else {
                return nil
            }

            store.removeValue(forKey: key)
            var combined = Data()
            for i in 0..<entry.expectedCount {
                if let piece = entry.chunks[i] {
                    combined.append(piece)
                }
            }
            var finalHeader = entry.baseHeader ?? frame.header
            finalHeader.chunkIndex = nil
            finalHeader.chunkCount = nil
            return WatchEnvelope(header: finalHeader, audioData: combined)
        }
    }
}
