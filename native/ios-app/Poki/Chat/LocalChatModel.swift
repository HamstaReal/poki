import Foundation
import MLXLLM
import MLXLMCommon
import os

/// The chat model on this iPhone.
///
/// Deliberately separate from `BacktapeModel`: that one is small and fast because it runs on
/// every skill decision; this one is as large as the phone allows because it plans and drives
/// the whole task. Both use the same `MLXLLM` engine already linked into the app.
///
/// Scaffold: the MLX calls below match `mlx-swift-lm` 3.32.x (`LLMModelFactory`,
/// `ModelConfiguration`, `ChatSession`). Confirm against the pinned revision before building.
@MainActor
final class LocalChatModel {
    static let shared = LocalChatModel()

    struct Choice: Identifiable, Hashable {
        let id: String          // Hugging Face repo id
        let name: String
        let weightsGB: Double   // 4-bit on disk, approximate
        let context: Int        // tokens we will actually allow
        let floorGB: Double     // free memory we refuse to go below

        static let qwen3B = Choice(
            id: "mlx-community/Qwen2.5-3B-Instruct-4bit",
            name: "Qwen2.5 3B", weightsGB: 1.8, context: 8_192, floorGB: 1.5)
        static let qwen3_4B = Choice(
            id: "mlx-community/Qwen3-4B-4bit",
            name: "Qwen3 4B", weightsGB: 2.3, context: 8_192, floorGB: 1.8)
        static let probe = Choice(
            id: "mlx-community/Qwen2.5-1.5B-Instruct-4bit",
            name: "Qwen2.5 1.5B", weightsGB: 0.9, context: 4_096, floorGB: 1.0)

        static let all: [Choice] = [.qwen3B, .qwen3_4B]
    }

    private let log = Logger(subsystem: "nz.zheha.poki", category: "local-model")

    private(set) var choice: Choice = .qwen3B
    private(set) var container: ModelContainer?
    private(set) var loading = false
    private(set) var progress: Double = 0
    private(set) var problem: String?

    var ready: Bool { container != nil }
    /// MLX runs on every Apple-silicon iPhone Poki supports. Kept as a property so the picker
    /// can hide the section on a future device that lacks it.
    var supported: Bool { true }

    /// Free memory the system says we may use right now.
    static var availableMemoryGB: Double {
        Double(os_proc_available_memory()) / 1_073_741_824.0
    }

    func select(_ choice: Choice) {
        guard choice != self.choice else { return }
        unload()
        self.choice = choice
    }

    /// Loads the weights if they are cached, downloading on first use.
    func load() async throws {
        guard container == nil, !loading else { return }

        let free = Self.availableMemoryGB
        guard free > choice.weightsGB + choice.floorGB else {
            throw LocalModelError.notEnoughMemory(
                need: choice.weightsGB + choice.floorGB, have: free)
        }

        loading = true
        defer { loading = false }
        do {
            let configuration = ModelConfiguration(id: choice.id)
            container = try await LLMModelFactory.shared.loadContainer(
                configuration: configuration
            ) { [weak self] update in
                // MLX reports download progress as a fraction; surface it in Settings.
                Task { @MainActor in self?.progress = update.fractionCompleted }
            }
            progress = 1
            problem = nil
            log.info("loaded \(self.choice.id, privacy: .public)")
        } catch {
            problem = error.localizedDescription
            log.error("load failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    func unload() {
        container = nil
        progress = 0
    }

    /// Called from the app's memory-warning handler, and when a task ends with no keep-alive.
    func releaseIfIdle(keepAliveOn: Bool) {
        guard !keepAliveOn else { return }
        unload()
    }

    /// Trims a transcript so the next turn fits the context we allow.
    ///
    /// Keeps: the owner's original ask, the last `look` result verbatim, and the most recent
    /// turns. Drops: older, larger tool results first. Screen element trees are the only things
    /// here that grow without bound, and losing the original ask would lose the task.
    static func trimmed(_ turns: [LocalTurn], context: Int) -> [LocalTurn] {
        guard !turns.isEmpty else { return [] }
        let firstOwner = turns.firstIndex { turn in
            if case .owner = turn { return true }
            return false
        }
        var budget = context - 1_024          // leave room for the reply
        var keptReversed: [LocalTurn] = []
        for (index, turn) in turns.enumerated().reversed() {
            if index == firstOwner { continue }   // always kept, added below
            let cost = turn.estimatedTokens
            if cost > budget, !turn.isLastLook { continue }
            budget -= cost
            keptReversed.append(turn)
            if budget <= 0 { break }
        }
        if let firstOwner { keptReversed.append(turns[firstOwner]) }
        return keptReversed.reversed()
    }
}

enum LocalModelError: LocalizedError {
    case notEnoughMemory(need: Double, have: Double)

    var errorDescription: String? {
        switch self {
        case .notEnoughMemory(let need, let have):
            String(
                format: "This iPhone has %.1f GB free; the model needs about %.1f GB. Close other apps or pick a smaller model.",
                have, need)
        }
    }
}
