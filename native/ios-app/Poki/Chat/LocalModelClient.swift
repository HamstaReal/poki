import Foundation
import MLXLLM
import MLXLMCommon
import PokiCore

/// One entry in the local conversation. Append-only, like `AnthropicClient.history`, but typed
/// because the JSON envelope protocol needs to tell the last `look` from everything else.
enum LocalTurn: Equatable {
    case owner(String)
    case model(String)
    case toolResult(call: String, name: String, text: String, jpeg: Data?)

    /// Rough cost in tokens: 4 characters per token, plus one line per screen element.
    var estimatedTokens: Int {
        switch self {
        case .owner(let text), .model(let text):
            return text.count / 4 + 8
        case .toolResult(_, _, let text, _):
            let lines = text.reduce(into: 0) { count, character in
                if character == "\n" { count += 1 }
            }
            return text.count / 4 + lines + 8
        }
    }

    var isLastLook: Bool {
        if case .toolResult(_, let name, _, _) = self { return name == "look" }
        return false
    }

    var rendered: String {
        switch self {
        case .owner(let text): return "OWNER: \(text)"
        case .model(let text): return "YOU: \(text)"
        case .toolResult(let call, let name, let text, _):
            return "TOOL_RESULT \(name) [\(call)]: \(text)"
        }
    }
}

/// Where the owner's chat-local pick lives. Kept out of `ModelKeys`, which is about accounts.
enum LocalChatPick {
    private static let key = "local.chat.model"

    @MainActor static var current: LocalModel? {
        // A sideloaded build gets no launch arguments, so the fork defaults to the on-device
        // model; the first task downloads it. Store "off" to fall back to a hosted account.
        guard let id = UserDefaults.standard.string(forKey: key) else {
            return .downloaded(LocalChatModel.Choice.all[0].id)
        }
        if id == "off" { return nil }
        if id == "apple" { return .apple }
        guard let choice = LocalChatModel.Choice.all.first(where: { $0.id == id }) else { return nil }
        return .downloaded(choice.id)
    }

    @MainActor static func set(_ model: LocalModel?) {
        switch model {
        case .none:
            UserDefaults.standard.removeObject(forKey: key)
        case .apple:
            UserDefaults.standard.set("apple", forKey: key)
        case .downloaded(let id):
            UserDefaults.standard.set(id, forKey: key)
            if let choice = LocalChatModel.Choice.all.first(where: { $0.id == id }) {
                LocalChatModel.shared.select(choice)
                // Selecting a model starts its download, so the first message can use it.
                Task { try? await LocalChatModel.shared.load() }
            }
        }
        ModelKeys.saved += 1
    }

    /// A hosted account was chosen for chat: stop the on-device default from taking over.
    @MainActor static func disable() {
        UserDefaults.standard.set("off", forKey: key)
        ModelKeys.saved += 1
    }
}

/// The chat's model, on this iPhone.
///
/// Implements `ModelClient` exactly as `AnthropicClient` does, so the pi loop and PokiCore's
/// approvals do not change. Tool calls travel as a JSON envelope in the prompt rather than
/// through MLX's tool API: one long-lived `ChatSession` keeps the KV cache across steps, and
/// the protocol survives MLX version drift. See IMPLEMENTATION.md for the trade-off.
@MainActor
final class LocalModelClient: ModelClient {
    private let model: LocalChatModel
    private var session: ChatSession?
    private var instructions: String?
    private var turns: [LocalTurn] = []
    private var tools: [ToolSpec] = []
    /// Rough size of what the live `ChatSession` has been told, so the context can be reset
    /// before the model refuses the prompt.
    private var sessionTokens = 0

    /// One conversation's identity, so the chat starts a new client when the pick changes.
    var signature: String { "local/" + model.choice.id }

    init(model: LocalChatModel = .shared) {
        self.model = model
    }

    // MARK: ModelClient

    func say(_ text: String) {
        turns.append(.owner(text))
    }

    func answer(_ call: ToolCall, _ result: PokiCore.ToolAnswer) {
        // The screenshot is not rendered into the prompt (text-only phase), so do not hold
        // hundreds of kilobytes of JPEG per step in memory.
        turns.append(.toolResult(call: call.id, name: call.name,
                                 text: result.text, jpeg: nil))
    }

    func forgetUnansweredQuestion() {
        if case .owner = turns.last { turns.removeLast() }
    }

    func next(instructions: String, tools: [ToolSpec]) async throws -> ModelTurn {
        self.instructions = instructions
        self.tools = tools

        do {
            try await model.load()
        } catch {
            throw ModelFailure(errorDescription: error.localizedDescription)
        }
        guard let container = model.container else {
            throw ModelFailure(errorDescription: "The model on this iPhone is not loaded.")
        }

        // Trim before rendering: the element tree is the only unbounded part.
        turns = LocalChatModel.trimmed(turns, context: model.choice.context)

        var reseed = session == nil
        let pending = turns.reduce(0) { $0 + $1.estimatedTokens }
        if session != nil, sessionTokens + pending > model.choice.context - 768 {
            // The session's own history cannot be trimmed, so start a new one and replay the
            // trimmed transcript. Without this, a long task dies on context overflow.
            session = nil
            sessionTokens = 0
            reseed = true
        }

        let session = makeSession(container)
        var prompt = buildPrompt(tools: tools, transcript: reseed)
        var reply = try await respond(session, to: prompt)
        sessionTokens += prompt.count / 4 + reply.count / 4

        var turn = envelope(reply)
        if turn == nil {
            // A small model that missed the envelope gets one correction before we give up.
            let correction = """
            Your last reply was not one JSON object. Reply with exactly one object and nothing else:
            {"tool":"<name>","args":{...}} or {"answer":"<text>"}
            """
            let second = try await respond(session, to: correction)
            sessionTokens += correction.count / 4 + second.count / 4
            reply = second
            turn = envelope(second)
            if turn == nil {
                turn = ModelTurn(texts: [second.trimmingCharacters(in: .whitespacesAndNewlines)],
                                 calls: [], ending: .done)
            }
        }

        turns.append(.model(reply))
        return turn ?? ModelTurn(texts: [reply], calls: [], ending: .done)
    }

    private func respond(_ session: ChatSession, to prompt: String) async throws -> String {
        do {
            return try await session.respond(to: prompt)
        } catch {
            throw ModelFailure(errorDescription:
                "The model on this iPhone stopped: \(error.localizedDescription)")
        }
    }

    // MARK: Prompt

    private func makeSession(_ container: ModelContainer) -> ChatSession {
        if let session { return session }
        // A fresh session per conversation, no MLX-side tools: the envelope is the protocol.
        // The instructions live in the session, not in every prompt, so the KV cache prefix
        // stays stable across steps.
        let made = ChatSession(container, instructions: instructions,
                               additionalContext: ["enable_thinking": false])
        session = made
        return made
    }

    /// The tool list every turn, then either the newest turn (the normal case, so the cached
    /// prefix is reused) or the whole trimmed transcript (after a context reset).
    private func buildPrompt(tools: [ToolSpec], transcript: Bool) -> String {
        var text = "Tools available now:"
        for tool in tools {
            let schema = (try? JSONSerialization.data(withJSONObject: tool.schema))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            text += "\n- \(tool.name): \(tool.description)\n  arguments: \(schema)"
        }
        if transcript {
            text += "\n\nConversation so far:\n"
                + turns.map(\.rendered).joined(separator: "\n")
                + "\n\nAnswer with the next single JSON object."
        } else {
            text += "\n\n" + (turns.last?.rendered ?? "OWNER: (continue)")
        }
        return text
    }

    // MARK: Parsing

    /// The envelope, or nil when the reply was not one. Accepts the aliases small models drift to.
    private func envelope(_ reply: String) -> ModelTurn? {
        let cleaned = reply
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let object = Self.firstJSONObject(in: cleaned) else { return nil }

        if let call = (object["tool"] as? String) ?? (object["name"] as? String) ?? (object["action"] as? String) {
            let arguments = (object["args"] as? [String: Any])
                ?? (object["arguments"] as? [String: Any])
                ?? (object["input"] as? [String: Any])
                ?? [:]
            let json = (try? JSONSerialization.data(withJSONObject: arguments))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return ModelTurn(
                texts: [],
                calls: [ToolCall(id: UUID().uuidString, name: call, arguments: json)],
                ending: .tools)
        }

        if let answer = (object["answer"] as? String) ?? (object["text"] as? String) {
            return ModelTurn(texts: [answer], calls: [], ending: .done)
        }

        return nil
    }

    /// The first balanced `{...}` in the text, ignoring braces inside strings.
    static func firstJSONObject(in text: String) -> [String: Any]? {
        let scalars = Array(text)
        guard let start = scalars.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        for index in start..<scalars.count {
            let character = scalars[index]
            if inString {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"": inString = true
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    let slice = String(scalars[start...index])
                    return (try? JSONSerialization.jsonObject(with: Data(slice.utf8)))
                        as? [String: Any]
                }
            default: break
            }
        }
        return nil
    }
}
