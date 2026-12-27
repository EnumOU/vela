import CoreFoundation
import Foundation

public struct T3PendingQuestion: Identifiable, Equatable, Sendable {
    public struct Prompt: Identifiable, Equatable, Sendable, Decodable {
        fileprivate struct Option: Decodable, Equatable, Sendable {
            let label: String
            let description: String?
            let value: String?
            let preview: String?
        }

        public let id: String
        public let header: String
        public let question: String
        public var text: String { question }
        public var options: [String] { choices.map(\.label) }
        public var optionDescriptions: [String] { choices.map { $0.description ?? "" } }
        public var allowsCustomAnswer: Bool { allowCustomAnswer ?? true }
        fileprivate let choices: [Option]
        fileprivate let multiSelect: Bool?
        fileprivate let allowCustomAnswer: Bool?
        fileprivate let initialAnswer: String?
        fileprivate let required: Bool?

        private enum CodingKeys: String, CodingKey {
            case id, header, question, choices = "options", multiSelect, allowCustomAnswer, initialAnswer, required
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            header = try container.decodeIfPresent(String.self, forKey: .header) ?? ""
            question = try container.decode(String.self, forKey: .question)
            choices = try container.decodeIfPresent([Option].self, forKey: .choices) ?? []
            multiSelect = try container.decodeIfPresent(Bool.self, forKey: .multiSelect)
            allowCustomAnswer = try container.decodeIfPresent(Bool.self, forKey: .allowCustomAnswer)
            initialAnswer = try container.decodeIfPresent(String.self, forKey: .initialAnswer)
            required = try container.decodeIfPresent(Bool.self, forKey: .required)
        }
    }

    public var id: String { requestId }
    public let threadId: String
    public let projectId: String
    public let runId: String
    public let requestId: String
    public let prompts: [Prompt]
    fileprivate let instanceId: UUID
    fileprivate let endpoint: String
}

extension T3MCPClient {
    public func pendingQuestion(threadId: String, projectId: String, runId: String,
                                requestId: String) async throws -> T3PendingQuestion {
        let request = PendingQuestionRequest(instance: instance, threadId: threadId, projectId: projectId,
                                             runId: runId, requestId: requestId)
        return try await request.read { name, args in
            try await self.callTool(name: name, arguments: args.mapValues(JSONValue.init(foundation:))).foundationValue
        }
    }

    public func respondToQuestion(_ question: T3PendingQuestion, answers: [String: String]) async throws {
        let request = PendingQuestionRequest(instance: instance, threadId: question.threadId,
                                             projectId: question.projectId, runId: question.runId,
                                             requestId: question.requestId)
        try await request.respond(question, answers: answers) { name, args in
            try await self.callTool(name: name, arguments: args.mapValues(JSONValue.init(foundation:))).foundationValue
        }
    }
}

struct PendingQuestionRequest {
    typealias Fields = [String: Any]
    typealias Call = (String, Fields) async throws -> Any
    let instance: T3InstanceConfig
    let threadId: String
    let projectId: String
    let runId: String
    let requestId: String

    private func nonblank(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func read(isolation: isolated (any Actor)? = #isolation, _ call: Call) async throws -> T3PendingQuestion {
        guard [threadId, projectId, runId, requestId].allSatisfy(nonblank) else {
            throw T3MCPError.invalidResponse("Incomplete question identity.")
        }
        let result = try await call("t3_pending_request", [
            "threadId": threadId, "requestId": requestId, "action": "read"
        ])
        guard let payload = result as? Fields,
              payload["kind"] as? String != "approval",
              payload["requestId"] as? String == requestId,
              let rows = payload["questions"] as? [Fields], !rows.isEmpty,
              JSONSerialization.isValidJSONObject(rows),
              let prompts = try? JSONDecoder().decode([T3PendingQuestion.Prompt].self,
                                                      from: JSONSerialization.data(withJSONObject: rows)),
              Set(prompts.map(\.id)).count == prompts.count else {
            throw T3MCPError.invalidResponse("Could not read the pending question.")
        }
        for prompt in prompts {
            guard nonblank(prompt.id), nonblank(prompt.text), prompt.multiSelect != true,
                  prompt.allowsCustomAnswer || !prompt.options.isEmpty,
                  Set(prompt.options).count == prompt.options.count,
                  prompt.choices.allSatisfy({ nonblank($0.label) }) else {
                throw T3MCPError.invalidResponse("Open this question in T3 Code to answer it.")
            }
        }
        return T3PendingQuestion(threadId: threadId, projectId: projectId, runId: runId,
                                 requestId: requestId, prompts: prompts, instanceId: instance.id,
                                 endpoint: instance.baseURLString)
    }

    func respond(isolation: isolated (any Actor)? = #isolation, _ question: T3PendingQuestion, answers: [String: String], call: Call) async throws {
        guard question.instanceId == instance.id, question.endpoint == instance.baseURLString,
              answers.count == question.prompts.count,
              question.prompts.allSatisfy({ prompt in
                  guard let answer = answers[prompt.id], nonblank(answer) else { return false }
                  return prompt.allowsCustomAnswer || prompt.options.contains(answer)
              }) else {
            throw T3MCPError.invalidResponse("Provide an explicit answer for each question on this instance.")
        }
        try Task.checkCancellation()
        let result = try await call("t3_pending_request", [
            "action": "respond", "threadId": threadId, "requestId": requestId, "answers": answers
        ])
        guard let receipt = result as? Fields, receipt["error"] == nil,
              let sequence = receipt["sequence"] as? NSNumber,
              CFGetTypeID(sequence) != CFBooleanGetTypeID(), let number = sequence as? Int, number >= 0 else {
            throw T3MCPError.invalidResponse("Answer delivery is unconfirmed. Check T3 Code before retrying.")
        }
    }
}
