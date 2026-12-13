import Foundation
import MLXLLM
import MLXLMCommon
import PokiCore

/// One entry in the local conversation. Append-only, like `AnthropicClient.history`, but typed
/// because the JSON envelope protocol needs to tell the last `look` from everything else.
enum LocalTurn {
    case owner(String)
    case model(String)
    case toolResult(call: String, name: String, text: String, jpeg: Data?)

    /// Rough cost in tokens: 4 characters per token, plus one line per screen element.
    var estimatedTokens: Int {
        switch self {
        case .owner(let text), .model(let text):
            return text.count / 4 + 8
        case .toolResult(_, _, let text, let jpeg):
            let lines = text.reduce(into: 0) { count, character in
                if character == "\n" { count += 1 }
            }
            return text.count / 4 + lines + (jpeg == nil ? 0 : 800)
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
            }
        }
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
        turns.append(.toolResult(call: call.id, name: call.name,
                                 text: result.text, jpeg: result.jpeg))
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

        let prompt = try render(instructions: instructions, tools: tools)
        let session = try makeSession(container)

        let reply: String
        do {
            reply = try await session.respond(to: prompt)
        } catch {
            throw ModelFailure(errorDescription:
                "The model on this iPhone stopped: \(error.localizedDescription)")
        }

        turns.append(.model(reply))
        return parse(reply)
    }

    // MARK: Prompt

    private func makeSession(_ container: ModelContainer) throws -> ChatSession {
        if let session { return session }
        // A fresh session per conversation, no MLX-side tools: the envelope is the protocol.
        // The instructions live in the session, not in every prompt, so the KV cache prefix
        // stays stable across steps.
        let made = ChatSession(container, instructions: instructions)
        session = made
        return made
    }

    private func render(instructions: String, tools: [ToolSpec]) throws -> String {
        // The session already holds `instructions`; repeat only the tool list and the new turn.
        var text = """
        Tools available now:
        """
        for tool in tools {
            let schema = (try? JSONSerialization.data(withJSONObject: tool.schema))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            text += "\n- \(tool.name): \(tool.description)\n  arguments: \(schema)"
        }
        // Only what the model has not seen yet: the session holds the rest.
        let fresh = turns.suffix(1).map(\.rendered).joined(separator: "\n")
        return text + "\n\n" + fresh
    }

    // MARK: Parsing

    /// Reads the envelope, repairing the shapes small models actually emit.
    private func parse(_ reply: String) -> ModelTurn {
        let cleaned = reply
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let object = Self.firstJSONObject(in: cleaned) else {
            return ModelTurn(texts: [cleaned], calls: [], ending: .done)
        }

        if let call = object["tool"] as? String {
            let arguments = object["args"] as? [String: Any] ?? [:]
            let json = (try? JSONSerialization.data(withJSONObject: arguments))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return ModelTurn(
                texts: [],
                calls: [ToolCall(id: UUID().uuidString, name: call, arguments: json)],
                ending: .tools)
        }

        if let answer = object["answer"] as? String {
            return ModelTurn(texts: [answer], calls: [], ending: .done)
        }

        // A bare object with neither key: show it rather than swallowing the turn.
        return ModelTurn(texts: [cleaned], calls: [], ending: .done)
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
