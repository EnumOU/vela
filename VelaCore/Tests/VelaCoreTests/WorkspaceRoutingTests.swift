import XCTest
@testable import VelaCore

final class WorkspaceRoutingTests: XCTestCase {
    private let client = RoutingClient()

    private func route(_ text: String, project: String? = "selected", focus: String? = nil) async -> VoiceRouterOutput {
        let instance = client.instance
        let context = VoiceRouterContext(instances: [instance], activeInstanceId: instance.id,
            assistantProjectId: project, focusedThread: focus.map {
                WatchedThread(instanceId: instance.id, instanceName: instance.name, threadId: $0, title: "Private")
            }, settings: VoiceAppSettings())
        return await VoiceCommandRouter(clientProvider: { [client] _ in client }).process(transcript: text, context: context)
    }

    func testPoliteLocalControlsDoNotRequireAnExternalRouter() async {
        let listing = await route("Please list threads.")
        XCTAssertTrue(listing.spokenReply.contains("No recent threads"))
        for request in ["Please switch to Test", "Palun lülitu Test"] {
            let result = await route(request)
            XCTAssertEqual(result.switchedInstanceId, client.instance.id)
        }
        let ambiguous = await route("Please switch to Test and send something", focus: "current")
        XCTAssertNil(ambiguous.switchedInstanceId)
        XCTAssertEqual(ambiguous.threadToWatch?.threadId, "current")
    }

    func testSwitchPhraseWithoutMatchingServerReachesFocusedConversation() async {
        let english = await route("Switch to the staging branch and run the tests", focus: "current")
        XCTAssertNil(english.switchedInstanceId)
        XCTAssertEqual(english.threadToWatch?.threadId, "current")

        let estonian = await route("Lülitu staging harule ja käivita testid", focus: "current")
        XCTAssertNil(estonian.switchedInstanceId)
        XCTAssertEqual(estonian.threadToWatch?.threadId, "current")

        let messages = await client.messages
        XCTAssertEqual(messages.map(VoiceCommandRouter.displayPrompt), [
            "Switch to the staging branch and run the tests",
            "Lülitu staging harule ja käivita testid"
        ])
    }

    func testNewThreadMidSentenceStaysInFocusedConversationAndLeadingCommandStripsPrefix() async {
        let englishMid = await route("Summarise the new thread from Anna", focus: "current")
        XCTAssertEqual(englishMid.threadToWatch?.threadId, "current")
        XCTAssertFalse(englishMid.startsNewConversation)

        let estonianMid = await route("Võta kokku uus vestlus Annaga", focus: "current")
        XCTAssertEqual(estonianMid.threadToWatch?.threadId, "current")
        XCTAssertFalse(estonianMid.startsNewConversation)

        let bareEn = await route("New thread", focus: "current")
        XCTAssertTrue(bareEn.startsNewConversation)
        XCTAssertNil(bareEn.threadToWatch)
        XCTAssertEqual(bareEn.spokenReply, "Starting a new conversation.")

        let bareEtContext = VoiceRouterContext(
            instances: [client.instance],
            activeInstanceId: client.instance.id,
            assistantProjectId: "selected",
            focusedThread: WatchedThread(instanceId: client.instance.id, instanceName: client.instance.name, threadId: "current", title: "Private"),
            settings: {
                var s = VoiceAppSettings()
                s.language = .estonian
                return s
            }()
        )
        let bareEt = await VoiceCommandRouter(clientProvider: { [client] _ in client })
            .process(transcript: "Uus vestlus.", context: bareEtContext)
        XCTAssertTrue(bareEt.startsNewConversation)
        XCTAssertNil(bareEt.threadToWatch)
        XCTAssertEqual(bareEt.spokenReply, "Alustan uut vestlust.")

        let leadingEn = await route("New thread: check the weather", focus: "current")
        XCTAssertEqual(leadingEn.threadToWatch?.threadId, "current")

        let leadingEt = await route("Uus vestlus: kontrolli ilma", focus: "current")
        XCTAssertEqual(leadingEt.threadToWatch?.threadId, "current")

        let messages = await client.messages
        XCTAssertEqual(messages.map(VoiceCommandRouter.displayPrompt), [
            "Summarise the new thread from Anna",
            "Võta kokku uus vestlus Annaga",
            "check the weather",
            "kontrolli ilma"
        ])
    }

    func testDirectRequestAndFocusedFollowUp() async {
        let first = await route("Turn off the light")
        XCTAssertEqual(first.threadToWatch?.threadId, "current")
        let next = await route("And the kitchen?", focus: "current")
        XCTAssertEqual(next.threadToWatch?.threadId, "current")
        let messages = await client.messages
        XCTAssertEqual(messages.map(VoiceCommandRouter.displayPrompt), ["Turn off the light", "And the kitchen?"])
    }

    func testObservationAndPreferencePassThroughWithConciseSpeechHintOnly() async {
        let statements = ["The light is on.", "I prefer the lights off at night."]
        for text in statements { _ = await route(text) }
        let messages = await client.messages
        XCTAssertEqual(messages.map(VoiceCommandRouter.displayPrompt), statements)
        for message in messages {
            XCTAssertTrue(message.contains("Reply concisely in plain spoken English"))
            XCTAssertFalse(message.contains("observation or remembered preference"))
            XCTAssertFalse(message.contains("T3 permissions"))
        }
    }

    func testMissingWorkspaceAndForeignFocusCannotLaunchOrSend() async {
        for project: String? in [nil, "  "] {
            let result = await route("Remember this", project: project)
            XCTAssertTrue(result.spokenReply.contains("Select a T3 workspace"))
            XCTAssertNil(result.threadToWatch)
        }
        let result = await route("Save that", focus: "foreign")
        XCTAssertNil(result.threadToWatch)
        let messages = await client.messages
        XCTAssertTrue(messages.isEmpty)
    }

    func testUnavailableToolDoesNotClaimSuccessOrExposeRawError() async {
        let result = await route("Check access", focus: "denied")
        XCTAssertNil(result.threadToWatch)
        XCTAssertTrue(result.spokenReply.contains("tool access"))
        XCTAssertFalse(result.spokenReply.contains("private"))
        let messages = await client.messages
        XCTAssertTrue(messages.isEmpty)
    }

    func testDeterministicControlsAndForwardingToT3() async {
        XCTAssertEqual(VoiceIntent("Please list instances."), .control(.listInstances))
        XCTAssertEqual(VoiceIntent("Switch to Test"), .control(.switchInstance(name: "test")))
        XCTAssertEqual(VoiceIntent("List threads"), .control(.listThreads))
        XCTAssertEqual(VoiceIntent("List routines"), .control(.listRoutines))
        XCTAssertEqual(VoiceIntent("Create a routine to check email every morning"), .message)
        XCTAssertEqual(VoiceIntent("What routines should I add?"), .message)

        let instancesReply = await route("List instances", project: nil)
        XCTAssertTrue(instancesReply.spokenReply.contains("Test"))

        let routineRequest = await route("Create a routine to check email every morning")
        XCTAssertEqual(routineRequest.threadToWatch?.threadId, "current")
    }

    func testBilingualVoiceHints() {
        for language in [VoiceLanguage.englishUS, .englishGB, .estonian] {
            let voice = VoiceCommandRouter.decoratePromptForVoice("Test", language: language)
            XCTAssertEqual(VoiceCommandRouter.displayPrompt(voice), "Test")
            XCTAssertTrue(voice.contains(language == .estonian ? "eesti keeles" : "plain spoken English"))
            XCTAssertFalse(voice.contains(language == .estonian ? "T3 õiguste" : "T3 permissions"))
        }
    }
}

private actor RoutingClient: T3MCPClientProtocol {
    nonisolated let instance = T3InstanceConfig(name: "Test", baseURLString: "https://test.invalid")
    var messages: [String] = []

    func readThread(threadId: String, limit: Int) async throws -> T3ThreadDetail {
        if threadId == "denied" { throw T3MCPError.toolError("private details") }
        return T3ThreadDetail(threadId: threadId, title: nil, status: nil, messages: [],
                              projectId: threadId == "current" ? "selected" : "other")
    }

    func startTask(title: String, message: String, projectId: String?, scratch: Bool, useWorktree: Bool,
                   runtimeMode: T3RuntimeMode?, modelSelection: T3ModelSelection?, generateTitle: Bool) async throws -> T3LaunchedThread {
        XCTAssertEqual(projectId, "selected")
        XCTAssertFalse(scratch)
        messages.append(message)
        return T3LaunchedThread(threadId: "current", title: title, status: "starting", rawSummary: "")
    }

    func sendToThread(threadId: String, message: String, mode: String) async throws -> String {
        XCTAssertEqual(threadId, "current")
        messages.append(message)
        return "sent"
    }

    func listProjects(limit: Int) async throws -> [T3Project] { fatalError() }
    func listThreads(projectId: String?, statuses: [String]?, titleContains: String?, limit: Int) async throws -> [T3ThreadSummary] { [] }
    func searchThreads(query: String, projectId: String?, limit: Int) async throws -> [T3ThreadSummary] { fatalError() }
    func controlRun(threadId: String, projectId: String, runId: String, action: T3RunAction,
                    clientRequestId: String) async throws -> T3RunOutcome { fatalError() }
    func organizeThread(threadId: String, action: T3ThreadOrganizeAction) async throws -> String { fatalError() }
    func fetchCapabilities() async throws -> [T3ProviderCapability] { fatalError() }
    func configureThread(threadId: String, modelSelection: T3ModelSelection) async throws -> String { fatalError() }
    func listScheduledTasks(projectId: String?) async throws -> [T3ScheduledRoutine] { fatalError() }
    func upsertScheduledTask(scheduledTaskId: String?, projectId: String?, title: String?, prompt: String?,
                             schedule: T3RoutineSchedule?, enabled: Bool?) async throws -> String { fatalError() }
    func deleteScheduledTask(scheduledTaskId: String) async throws -> String { fatalError() }
}
