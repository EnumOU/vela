import Foundation

public struct VoiceRouterOutput: Sendable {
    public let spokenReply: String
    public let switchedInstanceId: UUID?
    public let focusedThread: WatchedThread?
    public let threadToWatch: WatchedThread?
    public let startsNewConversation: Bool

    public init(
        spokenReply: String,
        switchedInstanceId: UUID? = nil,
        focusedThread: WatchedThread? = nil,
        threadToWatch: WatchedThread? = nil,
        startsNewConversation: Bool = false
    ) {
        self.spokenReply = spokenReply
        self.switchedInstanceId = switchedInstanceId
        self.focusedThread = focusedThread
        self.threadToWatch = threadToWatch
        self.startsNewConversation = startsNewConversation
    }
}

public struct VoiceRouterContext: Sendable {
    public let instances: [T3InstanceConfig]
    public let activeInstanceId: UUID?
    public let assistantProjectId: String?
    public let focusedThread: WatchedThread?
    public let settings: VoiceAppSettings

    public init(
        instances: [T3InstanceConfig],
        activeInstanceId: UUID?,
        assistantProjectId: String? = nil,
        focusedThread: WatchedThread? = nil,
        settings: VoiceAppSettings = VoiceAppSettings()
    ) {
        self.instances = instances
        self.activeInstanceId = activeInstanceId
        self.assistantProjectId = assistantProjectId
        self.focusedThread = focusedThread
        self.settings = settings
    }
}

/// Deterministic voice command router. App-local controls are handled locally;
/// all other utterances go straight to T3 Code MCP.
public final class VoiceCommandRouter: Sendable {
    private let clientProvider: @Sendable (T3InstanceConfig) -> any T3MCPClientProtocol

    public init(
        clientProvider: @escaping @Sendable (T3InstanceConfig) -> any T3MCPClientProtocol
    ) {
        self.clientProvider = clientProvider
    }

    public func handleLocalControl(_ control: VoiceLocalControl, context: VoiceRouterContext) async -> VoiceRouterOutput {
        let language = context.settings.language
        func localizedReply(_ key: String.LocalizationValue) -> VoiceRouterOutput {
            VoiceRouterOutput(spokenReply: CoreL10n.string(key, language: language))
        }

        guard !context.instances.isEmpty else {
            return localizedReply("No T3 Code instances are configured yet. Open Settings to add your first instance.")
        }

        switch control {
        case .listInstances:
            let names = context.instances.map(\.name).joined(separator: ", ")
            let active = context.instances.first { $0.id == context.activeInstanceId }?.name
                ?? CoreL10n.string("none", language: language)
            return localizedReply("Servers: \(names). Active: \(active).")

        case .switchInstance(let name):
            let matches = context.instances.filter { $0.name.lowercased() == name }
            guard matches.count == 1, let match = matches.first else {
                return localizedReply("Choose a server in Settings.")
            }
            return VoiceRouterOutput(
                spokenReply: CoreL10n.string("Switched to \(match.name).", language: language),
                switchedInstanceId: match.id
            )

        case .listThreads, .listRoutines:
            guard let instance = context.instances.first(where: { $0.id == context.activeInstanceId }),
                  let project = context.assistantProjectId,
                  !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return localizedReply("Select a T3 workspace first. I can’t verify its memory or tools.")
            }
            let client = clientProvider(instance)
            do {
                switch control {
                case .listThreads:
                    let threads = try await client.listThreads(projectId: project, statuses: nil, titleContains: nil, limit: 5)
                    try Task.checkCancellation()
                    let summary = threads.filter { $0.projectId == project }.prefix(4)
                        .map { "\($0.title) (\($0.status ?? "–"))" }.joined(separator: "; ")
                    return summary.isEmpty
                        ? localizedReply("No recent threads.")
                        : VoiceRouterOutput(spokenReply: summary)
                case .listRoutines:
                    let routines = try await client.listScheduledTasks(projectId: project)
                    try Task.checkCancellation()
                    let summary = routines.filter { $0.projectId == project }.map(\.title).joined(separator: ", ")
                    return summary.isEmpty
                        ? localizedReply("No routines found.")
                        : VoiceRouterOutput(spokenReply: summary)
                case .listInstances, .switchInstance:
                    return VoiceRouterOutput(spokenReply: "")
                }
            } catch {
                if Task.isCancelled { return VoiceRouterOutput(spokenReply: "") }
                return localizedReply("I couldn’t confirm the request. Check tool access and activity in the selected workspace.")
            }
        }
    }

    public func process(transcript: String, context: VoiceRouterContext) async -> VoiceRouterOutput {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return VoiceRouterOutput(spokenReply: "")
        }

        let language = context.settings.language
        func localizedReply(_ key: String.LocalizationValue) -> VoiceRouterOutput {
            VoiceRouterOutput(spokenReply: CoreL10n.string(key, language: language))
        }

        guard !context.instances.isEmpty else {
            return localizedReply("No T3 Code instances are configured yet. Open Settings to add your first instance.")
        }

        let intent = VoiceIntent(trimmed, serverNames: context.instances.map(\.name))
        if case .control(let control) = intent {
            return await handleLocalControl(control, context: context)
        }

        if case .newConversation(nil) = intent {
            return VoiceRouterOutput(
                spokenReply: CoreL10n.string("Starting a new conversation.", language: language),
                startsNewConversation: true
            )
        }

        guard let instance = context.instances.first(where: { $0.id == context.activeInstanceId }),
              let project = context.assistantProjectId,
              !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return localizedReply("Select a T3 workspace first. I can’t verify its memory or tools.")
        }
        let client = clientProvider(instance)
        let isNewConversation: Bool
        let outgoingText: String
        if case .newConversation(let prompt) = intent {
            isNewConversation = true
            outgoingText = prompt ?? trimmed
        } else {
            isNewConversation = false
            outgoingText = trimmed
        }
        let focus = isNewConversation ? nil : context.focusedThread

        if intent == .stop {
            guard let focus, focus.instanceId == instance.id, let run = focus.expectedRunId ?? focus.baselineRunId else {
                return localizedReply("Open Activity to stop a verified run.")
            }
            let outcome = try? await client.controlRun(
                threadId: focus.threadId,
                projectId: project,
                runId: run,
                action: .interrupt,
                clientRequestId: UUID().uuidString
            )
            switch outcome {
            case .stopped: return localizedReply("Stopped.")
            case .interruptRequested: return localizedReply("Stop requested.")
            default: return localizedReply("Stop isn’t confirmed.")
            }
        }

        do {
            let message = Self.decoratePromptForVoice(outgoingText, language: context.settings.language)
            let watched: WatchedThread
            if let focus {
                guard focus.instanceId == instance.id else {
                    return localizedReply("Select the original server first.")
                }
                let detail = try await client.readThread(threadId: focus.threadId, limit: 1)
                guard detail.threadId == focus.threadId, detail.projectId == project else {
                    return localizedReply("Reopen the conversation in the selected workspace.")
                }
                try Task.checkCancellation()
                let receipt = try await client.sendToThread(threadId: focus.threadId, message: message, mode: "auto")
                watched = WatchedThread(
                    instanceId: instance.id,
                    instanceName: instance.name,
                    threadId: focus.threadId,
                    title: focus.title,
                    lastKnownStatus: "running",
                    lastAnnouncedMessageCount: focus.lastAnnouncedMessageCount,
                    lastAnnouncedItemId: focus.lastAnnouncedItemId,
                    lastAnnouncedAssistantText: focus.lastAnnouncedAssistantText,
                    baselineRunId: focus.baselineRunId,
                    expectedRunId: T3MCPClient.runId(from: receipt),
                    awaitingNewReply: true
                )
            } else {
                try Task.checkCancellation()
                let launched = try await client.startTask(
                    title: String(outgoingText.prefix(48)),
                    message: message,
                    projectId: project,
                    scratch: false,
                    useWorktree: false,
                    runtimeMode: instance.defaultRuntimeMode,
                    modelSelection: context.settings.defaultModelSelection,
                    generateTitle: true
                )
                guard let id = launched.threadId, !id.isEmpty else {
                    return localizedReply("I couldn’t verify the new conversation.")
                }
                watched = WatchedThread(
                    instanceId: instance.id,
                    instanceName: instance.name,
                    threadId: id,
                    title: launched.title,
                    lastKnownStatus: launched.status ?? "starting",
                    lastAnnouncedMessageCount: 0,
                    expectedRunId: launched.runId,
                    awaitingNewReply: true
                )
            }
            return VoiceRouterOutput(
                spokenReply: CoreL10n.string("Request sent.", language: language),
                focusedThread: watched,
                threadToWatch: watched
            )
        } catch {
            if Task.isCancelled { return VoiceRouterOutput(spokenReply: "") }
            return localizedReply("I couldn’t confirm the request. Check tool access and activity in the selected workspace.")
        }
    }

    public static func decoratePromptForVoice(_ message: String, language: VoiceLanguage) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        return trimmed + speechHint(language)
    }

    public static func displayPrompt(_ message: String) -> String {
        var result = message
        while true {
            var next = RoutineTaskPromptContract.strip(result)
            for language in [VoiceLanguage.englishUS, .estonian] {
                for suffix in [legacyPolicyVoiceSuffix(language), speechHint(language)] where next.hasSuffix(suffix) {
                    next = String(next.dropLast(suffix.count))
                    break
                }
            }
            if next == result {
                return result
            }
            result = next
        }
    }

    private static func speechHint(_ language: VoiceLanguage) -> String {
        language == .estonian
            ? "\n\n(Vasta lühidalt ja loomulikult eesti keeles — vastus loetakse ette häälega, väldi koodiplokke ja pikki tabeleid.)"
            : "\n\n(Reply concisely in plain spoken English — this response will be read aloud, avoid markdown tables and code blocks.)"
    }

    /// Preserved only so `displayPrompt` can strip suffixes from historical messages.
    private static func legacyPolicyVoiceSuffix(_ language: VoiceLanguage) -> String {
        let policy = language == .estonian
            ? "Täida ainult kasutaja otsene soov või sel juhul kehtiv sõnaselge reegel T3 õiguste piires. Tähelepanek või meelde jäetud eelistus ei anna tegutsemiseks luba. Paku muudatust või küsi täpsustust. Kasuta ainult valitud tööruumi kinnitatud tööriistu ja mälu. Teata puuduvast ligipääsust ja kinnita ainult tõendatud tulemusi."
            : "Act only within a direct user request or an applicable explicit user rule and T3 permissions. An observation or remembered preference grants no authority. Suggest a change or ask for clarification. Use only confirmed tools and memory in the selected workspace. Report missing access and confirm only verified results."
        return "\n\n(" + policy + ")" + speechHint(language)
    }
}
