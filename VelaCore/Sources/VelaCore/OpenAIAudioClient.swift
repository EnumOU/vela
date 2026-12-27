import Foundation

public enum OpenAIAudioError: Error, LocalizedError {
    case missingAPIKey
    case invalidURL
    case insecureURL
    case httpError(Int, String)
    case invalidResponse(String)

    public var errorDescription: String? {
        localizedDescription(for: CoreL10n.preferredLanguage)
    }

    public func localizedDescription(for language: VoiceLanguage) -> String {
        switch self {
        case .missingAPIKey:
            return CoreL10n.string("OpenAI API key is not configured.", language: language)
        case .invalidURL:
            return CoreL10n.string("Invalid OpenAI API URL.", language: language)
        case .insecureURL:
            return CoreL10n.string("Refusing to send the OpenAI API key over unencrypted HTTP to a public host. Use HTTPS or a local address.", language: language)
        case .httpError(let status, let body):
            return CoreL10n.string("OpenAI HTTP \(status): \(body)", language: language)
        case .invalidResponse(let detail):
            return CoreL10n.string("Invalid OpenAI audio response: \(detail)", language: language)
        }
    }
}

/// Encodes 16-bit mono PCM samples into a standard RIFF WAVE container.
public enum WAVEncoder {
    public static func encodePCM16Mono(samples: [Int16], sampleRate: Int = 16_000) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let riffChunkSize = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        data.appendLittleEndian(riffChunkSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        data.appendLittleEndian(UInt32(16))               // PCM fmt chunk size
        data.appendLittleEndian(UInt16(1))                // PCM format
        data.appendLittleEndian(numChannels)
        data.appendLittleEndian(UInt32(sampleRate))
        data.appendLittleEndian(byteRate)
        data.appendLittleEndian(blockAlign)
        data.appendLittleEndian(bitsPerSample)

        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        data.appendLittleEndian(dataSize)

        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                data.append(UnsafeBufferPointer(start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self), count: Int(dataSize)))
            }
        }
        return data
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { bytes in
            append(contentsOf: bytes)
        }
    }
}

/// Stateless REST client for OpenAI's audio endpoints.
/// Defaults to `gpt-transcribe` (`/audio/transcriptions`) for STT and
/// `gpt-audio-1.5` (`/chat/completions` with audio modality) for TTS; both model IDs
/// can be overridden via `init` for testing or custom OpenAI-compatible endpoints.
public final class OpenAIAudioClient: Sendable {
    public static let transcriptionModel = "gpt-transcribe"
    public static let speechModel = "gpt-audio-1.5"

    private let session: URLSession
    public let transcriptionModel: String
    public let speechModel: String

    public init(
        session: URLSession = .shared,
        transcriptionModel: String = OpenAIAudioClient.transcriptionModel,
        speechModel: String = OpenAIAudioClient.speechModel
    ) {
        self.session = session
        self.transcriptionModel = transcriptionModel
        self.speechModel = speechModel
    }

    public func transcribe(
        wavData: Data,
        apiKey: String,
        settings: VoiceAppSettings,
        promptHints: [String] = []
    ) async throws -> String {
        let request = try transcriptionRequest(
            wavData: wavData, apiKey: apiKey, settings: settings, promptHints: promptHints
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let text = String(data: data, encoding: .utf8) ?? ""
            throw OpenAIAudioError.httpError(status, text.isEmpty ? "Transcription failed" : text)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw OpenAIAudioError.invalidResponse("Missing 'text' field from \(transcriptionModel)")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func transcriptionRequest(
        wavData: Data,
        apiKey: String,
        settings: VoiceAppSettings,
        promptHints: [String]
    ) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw OpenAIAudioError.missingAPIKey
        }
        let base = settings.openAIBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/audio/transcriptions") else {
            throw OpenAIAudioError.invalidURL
        }
        guard EndpointSecurity.isTransportSafe(url) else {
            throw OpenAIAudioError.insecureURL
        }

        let boundary = "----Vela\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()

        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        appendField("model", transcriptionModel)
        // GPT-Transcribe takes an array even for a single language hint.
        let languageField = transcriptionModel == "gpt-transcribe" ? "languages[]" : "language"
        appendField(languageField, settings.language.isoLanguageCode)
        appendField("response_format", "json")

        let cleanedHints = Array(Set(promptHints.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        let promptText: String
        if cleanedHints.isEmpty {
            promptText = "T3 Code voice command."
        } else {
            promptText = "T3 Code voice command. Relevant terms: \(cleanedHints.prefix(25).joined(separator: ", "))."
        }
        appendField("prompt", promptText)

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    public func synthesizeSpeech(
        text: String,
        apiKey: String,
        settings: VoiceAppSettings
    ) async throws -> Data {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw OpenAIAudioError.missingAPIKey
        }
        let base = settings.openAIBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/chat/completions") else {
            throw OpenAIAudioError.invalidURL
        }
        guard EndpointSecurity.isTransportSafe(url) else {
            throw OpenAIAudioError.insecureURL
        }

        let voice = settings.openAIVoice.isEmpty ? OpenAIVoice.cedar.rawValue : settings.openAIVoice
        let systemPrompt: String
        if settings.language == .estonian {
            systemPrompt = "Loe kasutaja tekst ette sõna-sõnalt loomulikus ja selges eesti keeles (mitte kunagi soome keeles). Ära lisa midagi omalt poolt ega jäta midagi vahele."
        } else {
            systemPrompt = "Read the user's message aloud verbatim in a natural, crisp conversational voice. Do not add any commentary, greetings, or extra words."
        }

        let payload: [String: Any] = [
            "model": speechModel,
            "modalities": ["text", "audio"],
            "audio": [
                "voice": voice,
                "format": "mp3"
            ],
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let text = String(data: data, encoding: .utf8) ?? ""
            throw OpenAIAudioError.httpError(status, text.isEmpty ? "Speech synthesis failed" : text)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let audioObj = message["audio"] as? [String: Any],
              let b64 = audioObj["data"] as? String,
              let mp3Data = Data(base64Encoded: b64) else {
            throw OpenAIAudioError.invalidResponse("Missing audio payload from \(speechModel)")
        }

        return mp3Data
    }
}
