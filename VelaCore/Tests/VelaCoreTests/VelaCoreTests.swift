import Foundation
import XCTest
@testable import VelaCore

final class VelaCoreTests: XCTestCase {
    func testInstanceURLNormalization() {
        let baseOnly = T3InstanceConfig(name: "workstation", baseURLString: "http://workstation:3773")
        XCTAssertEqual(baseOnly.mcpURL?.absoluteString, "http://workstation:3773/mcp")
        XCTAssertEqual(baseOnly.serverBaseURL?.absoluteString, "http://workstation:3773")

        let withPath = T3InstanceConfig(name: "vps", baseURLString: "https://t3.example.ts.net/mcp")
        XCTAssertEqual(withPath.mcpURL?.absoluteString, "https://t3.example.ts.net/mcp")
        XCTAssertEqual(withPath.serverBaseURL?.absoluteString, "https://t3.example.ts.net")
    }

    func testEndpointSecurityClassificationAndOpenAIHTTPBlocking() async throws {
        // Local and private hosts are allowed over HTTP; HTTPS is allowed everywhere.
        for raw in [
            "http://workstation:3773/mcp",
            "http://127.0.0.1:3773/mcp",
            "http://192.0.2.42:3773/mcp",
            "http://[::1]:3773/mcp",
            "http://localhost:3773/mcp",
            "http://mac.local:3773/mcp",
            "http://host.tailnet.ts.net:3773/mcp",
            "https://host.ts.net:8443/mcp",
            "https://example.com/mcp"
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(EndpointSecurity.isTransportSafe(url), raw)
            XCTAssertFalse(EndpointSecurity.isCleartextPublicURL(url), raw)
        }

        let publicHTTP = try XCTUnwrap(URL(string: "http://example.com/mcp"))
        XCTAssertFalse(EndpointSecurity.isTransportSafe(publicHTTP))
        XCTAssertTrue(EndpointSecurity.isCleartextPublicURL(publicHTTP))
        XCTAssertTrue(T3InstanceConfig(name: "Public", baseURLString: "http://example.com/mcp").usesCleartextPublicTransport)
        XCTAssertFalse(T3InstanceConfig(name: "Local", baseURLString: "http://workstation:3773").usesCleartextPublicTransport)
        XCTAssertFalse(T3InstanceConfig(name: "Tailscale", baseURLString: "https://host.ts.net:8443/mcp").usesCleartextPublicTransport)

        // OpenAIAudioClient refuses to send the API key over plain HTTP to a public host.
        var insecureSettings = VoiceAppSettings()
        insecureSettings.openAIBaseURL = "http://example.com/v1"
        let client = OpenAIAudioClient()
        do {
            _ = try await client.transcribe(wavData: Data([0, 1]), apiKey: "sk-test", settings: insecureSettings)
            XCTFail("Expected insecureURL error")
        } catch OpenAIAudioError.insecureURL {}

        do {
            _ = try await client.synthesizeSpeech(text: "Hello", apiKey: "sk-test", settings: insecureSettings)
            XCTFail("Expected insecureURL error")
        } catch OpenAIAudioError.insecureURL {}
    }

    func testCoreErrorsAndMessagesLocalizeToEstonian() {
        let pairs: [(String, String, String)] = [
            ("T3MCPError.invalidURL", T3MCPError.invalidURL.localizedDescription(for: .englishUS), T3MCPError.invalidURL.localizedDescription(for: .estonian)),
            ("T3MCPError.httpError", T3MCPError.httpError(503, "down").localizedDescription(for: .englishUS), T3MCPError.httpError(503, "down").localizedDescription(for: .estonian)),
            ("T3MCPError.unauthorized", T3MCPError.unauthorized.localizedDescription(for: .englishUS), T3MCPError.unauthorized.localizedDescription(for: .estonian)),
            ("T3MCPError.invalidResponse", T3MCPError.invalidResponse("x").localizedDescription(for: .englishUS), T3MCPError.invalidResponse("x").localizedDescription(for: .estonian)),
            ("T3MCPError.rpcError", T3MCPError.rpcError(-1, "x").localizedDescription(for: .englishUS), T3MCPError.rpcError(-1, "x").localizedDescription(for: .estonian)),
            ("T3MCPError.toolError", T3MCPError.toolError("x").localizedDescription(for: .englishUS), T3MCPError.toolError("x").localizedDescription(for: .estonian)),
            ("T3OAuthError.invalidServerURL", T3OAuthError.invalidServerURL.localizedDescription(for: .englishUS), T3OAuthError.invalidServerURL.localizedDescription(for: .estonian)),
            ("T3OAuthError.discoveryFailed", T3OAuthError.discoveryFailed("x").localizedDescription(for: .englishUS), T3OAuthError.discoveryFailed("x").localizedDescription(for: .estonian)),
            ("T3OAuthError.registrationFailed", T3OAuthError.registrationFailed("x").localizedDescription(for: .englishUS), T3OAuthError.registrationFailed("x").localizedDescription(for: .estonian)),
            ("T3OAuthError.missingAuthorizationCode", T3OAuthError.missingAuthorizationCode.localizedDescription(for: .englishUS), T3OAuthError.missingAuthorizationCode.localizedDescription(for: .estonian)),
            ("T3OAuthError.stateMismatch", T3OAuthError.stateMismatch.localizedDescription(for: .englishUS), T3OAuthError.stateMismatch.localizedDescription(for: .estonian)),
            ("T3OAuthError.tokenExchangeFailed", T3OAuthError.tokenExchangeFailed("x").localizedDescription(for: .englishUS), T3OAuthError.tokenExchangeFailed("x").localizedDescription(for: .estonian)),
            ("T3OAuthError.sessionExpired", T3OAuthError.sessionExpired.localizedDescription(for: .englishUS), T3OAuthError.sessionExpired.localizedDescription(for: .estonian)),
            ("T3OAuthError.notAuthorized", T3OAuthError.notAuthorized.localizedDescription(for: .englishUS), T3OAuthError.notAuthorized.localizedDescription(for: .estonian)),
            ("OpenAIAudioError.missingAPIKey", OpenAIAudioError.missingAPIKey.localizedDescription(for: .englishUS), OpenAIAudioError.missingAPIKey.localizedDescription(for: .estonian)),
            ("OpenAIAudioError.invalidURL", OpenAIAudioError.invalidURL.localizedDescription(for: .englishUS), OpenAIAudioError.invalidURL.localizedDescription(for: .estonian)),
            ("OpenAIAudioError.insecureURL", OpenAIAudioError.insecureURL.localizedDescription(for: .englishUS), OpenAIAudioError.insecureURL.localizedDescription(for: .estonian)),
            ("OpenAIAudioError.httpError", OpenAIAudioError.httpError(503, "Service Unavailable").localizedDescription(for: .englishUS), OpenAIAudioError.httpError(503, "Service Unavailable").localizedDescription(for: .estonian)),
            ("OpenAIAudioError.invalidResponse", OpenAIAudioError.invalidResponse("x").localizedDescription(for: .englishUS), OpenAIAudioError.invalidResponse("x").localizedDescription(for: .estonian)),
            ("KeychainError", KeychainError.unhandledStatus(-25300).localizedDescription(for: .englishUS), KeychainError.unhandledStatus(-25300).localizedDescription(for: .estonian)),
            ("CodecError.truncatedData", WatchEnvelopeCodec.CodecError.truncatedData.localizedDescription(for: .englishUS), WatchEnvelopeCodec.CodecError.truncatedData.localizedDescription(for: .estonian)),
            ("CodecError.invalidHeaderLength", WatchEnvelopeCodec.CodecError.invalidHeaderLength.localizedDescription(for: .englishUS), WatchEnvelopeCodec.CodecError.invalidHeaderLength.localizedDescription(for: .estonian)),
            ("SpeechTextCleaner", SpeechTextCleaner.cleanForSpeech("```swift\nlet a = 1\n```", language: .englishUS), SpeechTextCleaner.cleanForSpeech("```swift\nlet a = 1\n```", language: .estonian)),
            ("Schedule.weekdays", T3RoutineSchedule.weekdaySummary([1, 2, 3, 4, 5], language: .englishUS), T3RoutineSchedule.weekdaySummary([1, 2, 3, 4, 5], language: .estonian)),
            ("Schedule.webhook", T3RoutineSchedule(type: .webhook).formattedSummary(language: .englishUS), T3RoutineSchedule(type: .webhook).formattedSummary(language: .estonian))
        ]
        for (label, en, et) in pairs {
            XCTAssertFalse(et.isEmpty, "\(label) Estonian translation is empty")
            XCTAssertNotEqual(en, et, "\(label) Estonian translation matched English: \(en)")
        }
    }

    func testStructuredLoggerSubsystemAndPrivacyChecklist() {
        XCTAssertEqual(Log.subsystem, Bundle.main.bundleIdentifier ?? "org.example.vela")
        // Smoke-check all five diagnostic categories construct cleanly.
        Log.mcp.debug("test mcp category")
        Log.oauth.debug("test oauth category")
        Log.voice.debug("test voice category")
        Log.watch.debug("test watch category")
        Log.storage.debug("test storage category")
    }

    func testSpeechTextCleaner() {
        let raw = """
        ## Summary
        Updated [AuthClient](https://example.com) for thread 123e4567-e89b-12d3-a456-426614174000.
        ```swift
        let secret = 42
        ```
        - All **tests** passed.
        """
        let cleaned = SpeechTextCleaner.cleanForSpeech(raw)
        XCTAssertFalse(cleaned.contains("```"))
        XCTAssertFalse(cleaned.contains("123e4567-e89b-12d3-a456-426614174000"))
        XCTAssertTrue(cleaned.contains("AuthClient"))
        XCTAssertTrue(cleaned.contains("(code block omitted)"))
        XCTAssertTrue(cleaned.contains("All tests passed."))
    }

    func testDisplayPromptStripsRoutineTaskContractAndVoiceSuffixesWithoutAlteringUnrelatedPrompts() {
        let base = "Check recent Gmail conversations for messages that need my reply."
        let decorated = RoutineTaskPromptContract.decorate(base, enabled: true)
        XCTAssertEqual(VoiceCommandRouter.displayPrompt(decorated), base)

        let voiceAndContract = VoiceCommandRouter.decoratePromptForVoice(decorated, language: .estonian)
        XCTAssertEqual(VoiceCommandRouter.displayPrompt(voiceAndContract), base)

        let unrelated = "Mention [Vela Tasks v1] in the middle of my prompt.\n\n```json\n{\"ok\": true}\n```"
        XCTAssertEqual(VoiceCommandRouter.displayPrompt(unrelated), unrelated)
    }

    func testSpeechTextCleanerStripsRoutineTaskBlocksBeforeOmissionAndTruncation() {
        let validReport = """
        Alex moved the booking deadline to Wednesday at 17:00.

        ```vela-tasks
        {"version": 1, "coverage": "complete", "issues": [], "tasks": [{"source": "gmail", "title": "Confirm"}]}
        ```
        """
        XCTAssertEqual(
            SpeechTextCleaner.cleanForSpeech(validReport, language: .englishUS),
            "Alex moved the booking deadline to Wednesday at 17:00."
        )
        XCTAssertFalse(SpeechTextCleaner.cleanForSpeech(validReport, language: .estonian).contains("koodiplokk"))

        let malformedAndUnclosed = """
        Two emails need a reply today.

        ```vela-tasks
        {"version": 1, "coverage": "complete", "tasks": [{"title": "truncated mid stream
        """
        XCTAssertEqual(
            SpeechTextCleaner.cleanForSpeech(malformedAndUnclosed, maxChars: 60, language: .englishUS),
            "Two emails need a reply today."
        )

        // Unrelated code fences still produce the spoken omission cue while trailing task JSON is removed silently.
        let withUnrelatedCode = """
        Found a snippet:

        ```swift
        let deadline = "Wednesday"
        ```

        Reply before 17:00.

        ```vela-tasks
        {"version": 1, "coverage": "complete", "issues": [], "tasks": []}
        ```
        """
        let cleanedWithCode = SpeechTextCleaner.cleanForSpeech(withUnrelatedCode, language: .englishUS)
        XCTAssertEqual(cleanedWithCode, "Found a snippet: (code block omitted) Reply before 17:00.")
        XCTAssertFalse(cleanedWithCode.contains("vela-tasks"))

        // Long trailing task block must not trigger ellipsis truncation on short prose.
        let longTaskJSON = String(repeating: "a", count: 1200)
        let shortProseLongTask = "Short summary.\n\n```vela-tasks\n{\"version\":1,\"coverage\":\"complete\",\"issues\":[\"\(longTaskJSON)\"],\"tasks\":[]}\n```"
        XCTAssertEqual(SpeechTextCleaner.cleanForSpeech(shortProseLongTask, maxChars: 900), "Short summary.")
    }

    func testThreadWatcherSpeaksCleanReportWithoutRoutineTaskBlock() {
        let watched = WatchedThread(
            instanceId: UUID(),
            instanceName: "workstation",
            threadId: "thr_email",
            title: "Important Email",
            lastKnownStatus: "running",
            lastAnnouncedMessageCount: 1,
            expectedRunId: "run:2",
            awaitingNewReply: true
        )
        let reportWithBlock = """
        Alex moved the booking to Wednesday.

        ```vela-tasks
        {"version": 1, "coverage": "complete", "issues": [], "tasks": [{"source": "gmail", "title": "Confirm"}]}
        ```
        """
        let detail = T3ThreadDetail(
            threadId: "thr_email",
            title: "Important Email",
            status: "completed",
            latestRunId: "run:2",
            messages: [
                T3ThreadMessage(itemId: "u2", role: "user_message", text: "Check mail", runId: "run:2"),
                T3ThreadMessage(itemId: "a2", role: "assistant_message", text: reportWithBlock, runId: "run:2")
            ]
        )
        let announcement = ThreadWatcherEvaluator.evaluate(watched: watched, detail: detail, language: .englishUS)
        XCTAssertEqual(announcement?.spokenSummary, "Alex moved the booking to Wednesday.")

        let blockOnly = T3ThreadDetail(
            threadId: "thr_email",
            title: "Important Email",
            status: "completed",
            latestRunId: "run:2",
            messages: [
                T3ThreadMessage(itemId: "u2", role: "user_message", text: "Check mail", runId: "run:2"),
                T3ThreadMessage(
                    itemId: "a2",
                    role: "assistant_message",
                    text: "```vela-tasks\n{\"version\":1,\"coverage\":\"complete\",\"issues\":[],\"tasks\":[]}\n```",
                    runId: "run:2"
                )
            ]
        )
        let fallback = ThreadWatcherEvaluator.evaluate(watched: watched, detail: blockOnly, language: .englishUS)
        XCTAssertEqual(fallback?.spokenSummary, "Done.")
    }

    func testPKCES256RFC7636Vector() {
        // RFC 7636 Appendix B test vector
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let expected = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        XCTAssertEqual(PKCEHelper.codeChallengeS256(for: verifier), expected)
    }

    func testMCPSSEEnvelopeParsing() throws {
        let sse = """
        event: message
        data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\\"projects\\":[{\\"id\\":\\"p1\\",\\"title\\":\\"vela\\"}]}"}]}}

        """
        let envelope = try T3MCPClient.parseJSONRPCEnvelope(
            data: Data(sse.utf8),
            contentType: "text/event-stream; charset=utf-8"
        )
        let result = try XCTUnwrap(envelope["result"])
        let payload = try T3MCPClient.extractToolPayload(from: result)
        let dict = try XCTUnwrap(payload as? [String: Any])
        let projects = try XCTUnwrap(dict["projects"] as? [[String: Any]])
        XCTAssertEqual(projects.first?["title"] as? String, "vela")
    }

    func testRouterRequiresWorkspaceEvenWhenScratchLaunchIsPossible() async {
        let instance = T3InstanceConfig(name: "workstation", baseURLString: "http://workstation:3773/mcp")
        let mock = MockMCPClient(instance: instance)
        let router = VoiceCommandRouter(clientProvider: { _ in mock })

        let context = VoiceRouterContext(
            instances: [instance],
            activeInstanceId: instance.id,
            focusedThread: nil,
            settings: VoiceAppSettings(language: .englishUS)
        )

        let result = await router.process(transcript: "Check if the curtains are closed at home", context: context)
        XCTAssertTrue(mock.startedTasks.isEmpty)
        XCTAssertNil(result.threadToWatch)
        XCTAssertTrue(result.spokenReply.contains("workspace"))
    }

    func testThreadWatcherDetectsCompletion() {
        let watched = WatchedThread(
            instanceId: UUID(),
            instanceName: "workstation",
            threadId: "thr_1",
            title: "Hey can you check if the curtains are closed at",
            lastKnownStatus: "running",
            lastAnnouncedMessageCount: 1,
            lastAnnouncedAssistantText: nil
        )

        // Mid-turn assistant commentary while running should NOT interrupt the user.
        let stillRunning = T3ThreadDetail(
            threadId: "thr_1",
            title: "Hey can you check if the curtains are closed at",
            status: "running",
            messages: [
                T3ThreadMessage(role: "user_message", text: "Hey can you check if the curtains are closed at home"),
                T3ThreadMessage(role: "assistant_message", text: "I'll check which curtains are connected.")
            ]
        )
        XCTAssertNil(ThreadWatcherEvaluator.evaluate(watched: watched, detail: stillRunning, language: .englishUS))

        // Final reply once completed should speak the answer directly without repeating the prompt title.
        let completed = T3ThreadDetail(
            threadId: "thr_1",
            title: "Hey can you check if the curtains are closed at",
            status: "completed",
            messages: [
                T3ThreadMessage(role: "user_message", text: "Hey can you check if the curtains are closed at home"),
                T3ThreadMessage(role: "assistant_message", text: "Yes. All curtains are fully closed.")
            ]
        )
        let announcement = ThreadWatcherEvaluator.evaluate(
            watched: watched,
            detail: completed,
            language: .englishUS,
            includeContextPrefix: false
        )
        XCTAssertEqual(announcement?.isDoneWatching, true)
        XCTAssertEqual(announcement?.spokenSummary, "Yes. All curtains are fully closed.")
    }

    func testNestedThreadDetailParsing() {
        let raw: [String: Any] = [
            "thread": [
                "threadId": "mcp:123",
                "title": "Curtain status",
                "status": "completed"
            ],
            "items": [
                ["position": 10, "type": "assistant_message", "text": "All closed."],
                ["position": 0, "type": "user_message", "text": "Check curtains"],
                ["position": 2, "type": "assistant_message", "text": "Checking now..."]
            ]
        ]
        let detail = T3MCPClient.parseThreadDetail(threadId: "mcp:123", dict: raw)
        XCTAssertEqual(detail.title, "Curtain status")
        XCTAssertEqual(detail.status, "completed")
        XCTAssertEqual(detail.messages.count, 3)
        XCTAssertEqual(detail.messages.last?.text, "All closed.")
    }

    func testThreadWatcherIgnoresStaleCompletedTurnAfterFollowUp() {
        // Simulates sending a follow-up to a thread whose previous turn was already "completed".
        let watchedAfterFollowUp = WatchedThread(
            instanceId: UUID(),
            instanceName: "workstation",
            threadId: "thr_curtains",
            title: "Curtains",
            lastKnownStatus: "running",
            lastAnnouncedMessageCount: 2,
            lastAnnouncedItemId: "item_turn_1",
            lastAnnouncedAssistantText: "All curtains are closed.",
            baselineRunId: "run:1",
            awaitingNewReply: true
        )

        // Poll fires before T3 flips status to running -> still sees turn 1's completed state.
        let stalePoll = T3ThreadDetail(
            threadId: "thr_curtains",
            title: "Curtains",
            status: "completed",
            latestRunId: "run:1",
            messages: [
                T3ThreadMessage(itemId: "item_user_1", role: "user_message", text: "Check curtains"),
                T3ThreadMessage(itemId: "item_turn_1", role: "assistant_message", text: "All curtains are closed.")
            ]
        )
        XCTAssertNil(
            ThreadWatcherEvaluator.evaluate(watched: watchedAfterFollowUp, detail: stalePoll, language: .englishUS)
        )

        // Turn 2 finishes with a brand-new itemId & runId (even if the text happens to be identical!).
        let freshCompletion = T3ThreadDetail(
            threadId: "thr_curtains",
            title: "Curtains",
            status: "completed",
            latestRunId: "run:2",
            messages: [
                T3ThreadMessage(itemId: "item_user_1", role: "user_message", text: "Check curtains"),
                T3ThreadMessage(itemId: "item_turn_1", role: "assistant_message", text: "All curtains are closed."),
                T3ThreadMessage(itemId: "item_user_2", role: "user_message", text: "Close all curtains"),
                T3ThreadMessage(itemId: "item_turn_2", role: "assistant_message", text: "All curtains are closed.")
            ]
        )
        let announcement = ThreadWatcherEvaluator.evaluate(
            watched: watchedAfterFollowUp,
            detail: freshCompletion,
            language: .englishUS
        )
        XCTAssertEqual(announcement?.isDoneWatching, true)
        XCTAssertEqual(announcement?.spokenSummary, "All curtains are closed.")
        XCTAssertEqual(announcement?.watched.lastAnnouncedItemId, "item_turn_2")
        XCTAssertEqual(announcement?.watched.baselineRunId, "run:2")
    }

    func testScheduledRoutineParsingAndSummaries() throws {
        let raw: [String: Any] = [
            "tasks": [
                [
                    "scheduledTaskId": "sched_1",
                    "title": "Morning Brief",
                    "prompt": "Check calendar and home sensors",
                    "enabled": true,
                    "schedule": [
                        "type": "fixed_time",
                        "timeOfDay": "07:30",
                        "weekdays": [1, 2, 3, 4, 5]
                    ],
                    "projectId": "mcp:assistant"
                ],
                [
                    "scheduledTaskId": "sched_2",
                    "title": "Greenhouse Check",
                    "prompt": "Verify temperature",
                    "enabled": false,
                    "schedule": [
                        "type": "interval",
                        "everyMs": 7_200_000
                    ],
                    "projectId": "mcp:assistant"
                ]
            ]
        ]
        let routines = try T3MCPClient.parseScheduledRoutineList(raw, projectId: "mcp:assistant")
        XCTAssertEqual(routines.count, 2)
        XCTAssertEqual(routines[0].title, "Morning Brief")
        XCTAssertEqual(routines[0].schedule.humanReadableSummary, "Weekdays at 07:30")
        XCTAssertEqual(routines[1].enabled, false)
        XCTAssertEqual(routines[1].schedule.humanReadableSummary, "Every 2 hours")
    }

    func testProviderCapabilitiesParsingFiltersDisabledAndExtractsEffort() {
        let raw: [String: Any] = [
            "providers": [
                [
                    "providerInstanceId": "disabled-provider",
                    "driverKind": "disabled-provider",
                    "displayName": "Model",
                    "constraints": ["Provider instance is disabled."],
                    "models": [["id": "disabled-model"]]
                ],
                [
                    "providerInstanceId": "primary",
                    "driverKind": "primary",
                    "displayName": "Primary",
                    "constraints": [],
                    "models": [
                        [
                            "id": "model-one",
                            "label": "Model One",
                            "favorite": true,
                            "options": [
                                ["id": "thought_level", "values": ["low", "medium", "high", "xhigh"], "default": "high"]
                            ]
                        ]
                    ]
                ],
                [
                    "providerInstanceId": "secondary-demo",
                    "driverKind": "secondary",
                    "displayName": "Secondary",
                    "constraints": [],
                    "models": [
                        [
                            "id": "model-two",
                            "options": [
                                ["id": "reasoningEffort", "values": ["low", "medium", "high"], "default": "low"]
                            ]
                        ]
                    ]
                ]
            ]
        ]

        let providers = T3MCPClient.parseProviderCapabilities(raw)
        XCTAssertEqual(providers.count, 2)
        XCTAssertEqual(providers[0].displayName, "Primary")
        XCTAssertEqual(providers[0].models[0].effortOption?.optionId, "thought_level")
        XCTAssertEqual(providers[1].models[0].effortOption?.optionId, "reasoningEffort")

        let sel = T3ModelSelection(
            provider: "primary",
            instanceId: "primary",
            model: "model-one",
            effortOptionId: "thought_level",
            effortValue: "high"
        )
        let dict = sel.toMCPDictionary()
        XCTAssertEqual(dict["model"] as? String, "model-one")
        XCTAssertEqual((dict["options"] as? [String: String])?["thought_level"], "high")
    }

    func testTranscriptionLanguageFieldMatchesModel() throws {
        let wav = WAVEncoder.encodePCM16Mono(samples: [0, 1, -1])
        let cases: [(OpenAIAudioClient, VoiceLanguage, String, String)] = [
            (OpenAIAudioClient(), .englishUS, "languages[]", "en"),
            (OpenAIAudioClient(), .englishGB, "languages[]", "en"),
            (OpenAIAudioClient(), .estonian, "languages[]", "et"),
            (OpenAIAudioClient(transcriptionModel: "whisper-1"), .estonian, "language", "et")
        ]
        for (client, language, field, code) in cases {
            let request = try client.transcriptionRequest(
                wavData: wav,
                apiKey: "stub",
                settings: VoiceAppSettings(language: language, openAIBaseURL: "https://example.com/v1"),
                promptHints: ["T3 Code"]
            )
            let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            let fields = body.components(separatedBy: "Content-Disposition: form-data; ")
                .filter { $0.hasPrefix("name=\"language") }
                .map { $0.components(separatedBy: "\r\n--")[0] }
            XCTAssertEqual(fields, ["name=\"\(field)\"\r\n\r\n\(code)"], "\(client.transcriptionModel) \(language)")
        }
    }

    func testWAVEncoderProducesValidRIFFHeader() {
        let samples: [Int16] = [0, 1000, -1000, 32767, -32768]
        let wav = WAVEncoder.encodePCM16Mono(samples: samples, sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + samples.count * 2)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
    }

    func testWatchEnvelopeCodecRoundTrip() throws {
        let audio = Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02, 0x03, 0x04])
        let header = WatchEnvelopeHeader(
            kind: .voiceAudio,
            requestId: "req_42",
            threadId: "thr_9",
            languageCode: "et",
            audioFormat: "wav"
        )
        let encoded = try WatchEnvelopeCodec.encode(WatchEnvelope(header: header, audioData: audio))
        let decoded = try WatchEnvelopeCodec.decode(encoded)
        XCTAssertEqual(decoded.header, header)
        XCTAssertEqual(decoded.audioData, audio)

        let textOnlyHeader = WatchEnvelopeHeader(kind: .status, requestId: "req_42", statusText: "Thinking…")
        let encodedNoAudio = try WatchEnvelopeCodec.encode(WatchEnvelope(header: textOnlyHeader, audioData: nil))
        let decodedNoAudio = try WatchEnvelopeCodec.decode(encodedNoAudio)
        XCTAssertEqual(decodedNoAudio.header, textOnlyHeader)
        XCTAssertNil(decodedNoAudio.audioData)

        // Verify large 250 KB audio payload chunks cleanly under WatchConnectivity's 64 KB limit
        let bigAudio = Data((0..<250_000).map { UInt8($0 & 0xFF) })
        let bigHeader = WatchEnvelopeHeader(
            kind: .reply,
            requestId: "req_big",
            threadId: "thr_9",
            languageCode: "et-EE",
            replyText: "Kõik kardinad on nüüd kinni.",
            audioFormat: "mp3"
        )
        let frames = try WatchEnvelopeCodec.encodeChunked(WatchEnvelope(header: bigHeader, audioData: bigAudio))
        XCTAssertGreaterThan(frames.count, 5)
        for frame in frames {
            XCTAssertLessThan(frame.count, 42_000)
        }

        let reassembler = WatchEnvelopeReassembler()
        var reconstructed: WatchEnvelope?
        for frame in frames {
            reconstructed = try reassembler.ingest(frame)
        }
        XCTAssertEqual(reconstructed?.header, bigHeader)
        XCTAssertEqual(reconstructed?.audioData, bigAudio)
    }

    func testDailyStreamNamingFormatAndDetection() {
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 8
        comps.hour = 12
        let date = Calendar(identifier: .gregorian).date(from: comps)!
        let title = DailyStreamNaming.todayTitle(for: date)
        XCTAssertEqual(title, "Vela · Tue, Dec 8")
        XCTAssertTrue(DailyStreamNaming.isDailyStreamTitle(title))
        XCTAssertFalse(DailyStreamNaming.isDailyStreamTitle("Close living room curtains"))
    }

    func testVoiceAppSettingsIgnoresLegacyFields() throws {
        let legacyJSON = """
        {
          "language": "et-EE",
          "autoStartListening": true,
          "silenceTimeoutSeconds": 2.0,
          "sttEngine": "apple",
          "ttsEngine": "openai",
          "openAIVoice": "nova",
          "openAITTSSpeed": 1.25,
          "openAIModel": "gpt-4o-mini",
          "openAIBaseURL": "https://api.example.invalid/v1",
          "pollIntervalSeconds": 4.0
        }
        """
        let decoded = try JSONDecoder().decode(VoiceAppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.language, .estonian)
        XCTAssertEqual(decoded.autoStartListening, true)
        XCTAssertEqual(decoded.silenceTimeoutSeconds, 2.0)
        XCTAssertEqual(decoded.sttEngine, .appleSystem)
        XCTAssertEqual(decoded.ttsEngine, .openAI)
        XCTAssertEqual(decoded.openAIVoice, "nova")
        XCTAssertEqual(decoded.openAIBaseURL, "https://api.example.invalid/v1")
        XCTAssertEqual(decoded.pollIntervalSeconds, 4.0)
        XCTAssertEqual(decoded.autoSettleRoutineThreads, false)

        var updated = decoded
        updated.autoSettleRoutineThreads = true
        let encoded = try JSONEncoder().encode(updated)
        let roundTripped = try JSONDecoder().decode(VoiceAppSettings.self, from: encoded)
        XCTAssertEqual(roundTripped.autoSettleRoutineThreads, true)
    }

    func testThreadSnoozeParsingAndNeedsAttention() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-29T12:00:00Z"))

        let listPayload: [String: Any] = [
            "threads": [
                [
                    "id": "thr-future-snooze",
                    "title": "Snoozed until tomorrow",
                    "status": "completed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozedUntil": "2026-12-30T12:00:00Z"
                ],
                [
                    "id": "thr-expired-snooze",
                    "title": "Expired snooze",
                    "status": "completed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozed": true,
                    "snoozedUntil": "2026-12-29T11:59:59Z"
                ],
                [
                    "id": "thr-exact-boundary",
                    "title": "Exact expiry boundary",
                    "status": "completed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozedUntil": "2026-12-29T12:00:00Z"
                ],
                [
                    "id": "thr-indefinite-snooze",
                    "title": "Indefinite snooze",
                    "status": "completed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozed": true,
                    "snoozedUntil": NSNull()
                ],
                [
                    "id": "thr-explicit-false",
                    "title": "Explicitly unsnoozed",
                    "status": "completed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozed": false
                ],
                [
                    "id": "thr-contradictory",
                    "title": "Contradictory snooze metadata",
                    "status": "completed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozed": false,
                    "snoozedUntil": "2026-12-30T12:00:00Z"
                ],
                [
                    "id": "thr-invalid-ts",
                    "title": "Invalid snooze timestamp",
                    "status": "completed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozedUntil": "not-a-timestamp"
                ],
                [
                    "id": "thr-waiting-snoozed",
                    "title": "Waiting while snoozed",
                    "status": "waiting",
                    "projectId": "p1",
                    "settled": false,
                    "snoozedUntil": "2026-12-30T12:00:00Z"
                ],
                [
                    "id": "thr-failed-snoozed",
                    "title": "Failed while snoozed",
                    "status": "failed",
                    "projectId": "p1",
                    "settled": false,
                    "snoozed": true
                ]
            ]
        ]

        let summaries = Dictionary(uniqueKeysWithValues: T3MCPClient.parseThreadList(listPayload).map { ($0.id, $0) })

        let future = try XCTUnwrap(summaries["thr-future-snooze"])
        XCTAssertNil(future.snoozedState)
        XCTAssertEqual(future.snoozedUntil, "2026-12-30T12:00:00Z")
        XCTAssertTrue(future.isSnoozed(at: now))
        XCTAssertFalse(future.needsAction)
        XCTAssertFalse(future.needsAttention(at: now))

        let expired = try XCTUnwrap(summaries["thr-expired-snooze"])
        XCTAssertEqual(expired.snoozedState, true)
        XCTAssertEqual(expired.snoozedUntil, "2026-12-29T11:59:59Z")
        XCTAssertFalse(expired.isSnoozed(at: now))
        XCTAssertTrue(expired.needsAttention(at: now))

        let boundary = try XCTUnwrap(summaries["thr-exact-boundary"])
        XCTAssertFalse(boundary.isSnoozed(at: now))
        XCTAssertTrue(boundary.needsAttention(at: now))

        let indefinite = try XCTUnwrap(summaries["thr-indefinite-snooze"])
        XCTAssertEqual(indefinite.snoozedState, true)
        XCTAssertNil(indefinite.snoozedUntil)
        XCTAssertTrue(indefinite.isSnoozed(at: now))
        XCTAssertFalse(indefinite.needsAttention(at: now))

        let explicitFalse = try XCTUnwrap(summaries["thr-explicit-false"])
        XCTAssertEqual(explicitFalse.snoozedState, false)
        XCTAssertNil(explicitFalse.snoozedUntil)
        XCTAssertFalse(explicitFalse.isSnoozed(at: now))
        XCTAssertTrue(explicitFalse.needsAttention(at: now))

        let contradictory = try XCTUnwrap(summaries["thr-contradictory"])
        XCTAssertNil(contradictory.snoozedState)
        XCTAssertNil(contradictory.snoozedUntil)
        XCTAssertFalse(contradictory.isSnoozed(at: now))
        XCTAssertTrue(contradictory.needsAttention(at: now))

        let invalidTs = try XCTUnwrap(summaries["thr-invalid-ts"])
        XCTAssertNil(invalidTs.snoozedState)
        XCTAssertNil(invalidTs.snoozedUntil)
        XCTAssertFalse(invalidTs.isSnoozed(at: now))
        XCTAssertTrue(invalidTs.needsAttention(at: now))

        // Waiting and failed threads still need action unless settled.
        let waiting = try XCTUnwrap(summaries["thr-waiting-snoozed"])
        XCTAssertTrue(waiting.isSnoozed(at: now))
        XCTAssertTrue(waiting.needsAction)
        XCTAssertTrue(waiting.needsAttention(at: now))

        let failed = try XCTUnwrap(summaries["thr-failed-snoozed"])
        XCTAssertTrue(failed.isSnoozed(at: now))
        XCTAssertTrue(failed.needsAction)
        XCTAssertTrue(failed.needsAttention(at: now))

        // Detail parsing forwards snooze metadata onto threadSummary.
        let detailRaw: [String: Any] = [
            "thread": [
                "threadId": "thr-detail-snooze",
                "projectId": "p1",
                "title": "Detail snoozed",
                "status": "completed",
                "settled": false,
                "snoozed": true,
                "snoozedUntil": "2026-12-30T09:00:00+02:00"
            ],
            "items": []
        ]
        let detail = T3MCPClient.parseThreadDetail(threadId: "thr-detail-snooze", dict: detailRaw)
        XCTAssertEqual(detail.snoozed, true)
        XCTAssertEqual(detail.snoozedUntil, "2026-12-30T09:00:00+02:00")
        XCTAssertTrue(detail.threadSummary.isSnoozed(at: now))
        XCTAssertFalse(detail.threadSummary.needsAttention(at: now))
    }
}

private final class MockMCPClient: T3MCPClientProtocol, @unchecked Sendable {
    let instance: T3InstanceConfig
    var startedTasks: [(title: String, message: String, scratch: Bool)] = []

    init(instance: T3InstanceConfig) {
        self.instance = instance
    }

    func listProjects(limit: Int) async throws -> [T3Project] {
        [T3Project(id: "proj_1", title: "vela")]
    }

    func listThreads(projectId: String?, statuses: [String]?, titleContains: String?, limit: Int) async throws -> [T3ThreadSummary] {
        []
    }

    func searchThreads(query: String, projectId: String?, limit: Int) async throws -> [T3ThreadSummary] {
        []
    }

    func readThread(threadId: String, limit: Int) async throws -> T3ThreadDetail {
        T3ThreadDetail(threadId: threadId, title: "Mock", status: "completed", messages: [])
    }

    func startTask(
        title: String,
        message: String,
        projectId: String?,
        scratch: Bool,
        useWorktree: Bool,
        runtimeMode: T3RuntimeMode?,
        modelSelection: T3ModelSelection?,
        generateTitle: Bool
    ) async throws -> T3LaunchedThread {
        startedTasks.append((title: title, message: message, scratch: scratch))
        return T3LaunchedThread(threadId: "thr_123", title: title, status: "starting", rawSummary: "ok")
    }

    func sendToThread(threadId: String, message: String, mode: String) async throws -> String {
        "sent"
    }

    func controlRun(threadId: String, projectId: String, runId: String,
                    action: T3RunAction, clientRequestId: String) async throws -> T3RunOutcome {
        .unsupported
    }

    func organizeThread(threadId: String, action: T3ThreadOrganizeAction) async throws -> String {
        "organized"
    }

    func fetchCapabilities() async throws -> [T3ProviderCapability] {
        []
    }

    func configureThread(threadId: String, modelSelection: T3ModelSelection) async throws -> String {
        "configured"
    }

    func listScheduledTasks(projectId: String?) async throws -> [T3ScheduledRoutine] {
        []
    }

    func upsertScheduledTask(
        scheduledTaskId: String?,
        projectId: String?,
        title: String?,
        prompt: String?,
        schedule: T3RoutineSchedule?,
        enabled: Bool?
    ) async throws -> String {
        "scheduled"
    }

    func deleteScheduledTask(scheduledTaskId: String) async throws -> String {
        "deleted"
    }
}
