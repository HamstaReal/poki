import Foundation
import MLXLLM
import MLXLMCommon
import os

/// The chat model on this iPhone.
///
/// Deliberately separate from `BacktapeModel`: that one is small and fast because it runs on
/// every skill decision; this one is as large as the phone allows because it plans and drives
/// the whole task. Both use the same `MLXLLM` engine already linked into the app, and the same
/// directory-based loading path (`loadContainer(from:using:)`) — `mlx-swift-lm` 3.32.3 has no
/// `loadContainer(configuration:)`, and its Hugging Face downloader is not a product of that
/// package, so the snapshot is fetched here first.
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
        static let qwen35_4B = Choice(
            id: "mlx-community/Qwen3.5-4B-4bit",
            name: "Qwen3.5 4B", weightsGB: 2.4, context: 8_192, floorGB: 1.8)
        static let probe = Choice(
            id: "mlx-community/Qwen2.5-1.5B-Instruct-4bit",
            name: "Qwen2.5 1.5B", weightsGB: 0.9, context: 4_096, floorGB: 1.0)

        static let all: [Choice] = [.qwen3B, .qwen3_4B, .qwen35_4B]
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

    /// Downloaded snapshots live outside the app's Documents: they are build input, not user work.
    static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("LocalModels", isDirectory: true)
    }

    /// Whether this chat model's snapshot is already on disk, without loading it.
    static func isDownloaded(_ id: String) -> Bool {
        let config = modelsDirectory.appendingPathComponent(id).appendingPathComponent("config.json")
        return FileManager.default.fileExists(atPath: config.path)
    }

    func select(_ choice: Choice) {
        guard choice != self.choice else { return }
        unload()
        self.choice = choice
    }

    /// Loads the model, downloading the snapshot on first use.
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
            let folder = try await ensureDownloaded()
            container = try await LLMModelFactory.shared.loadContainer(
                from: folder, using: BacktapeTokenizerLoader())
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

    // MARK: Download

    /// Returns a folder holding the snapshot, fetching it once.
    private func ensureDownloaded() async throws -> URL {
        let folder = Self.modelsDirectory.appendingPathComponent(choice.id, isDirectory: true)
        let config = folder.appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: config.path) { return folder }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = try await Self.snapshotFiles(choice.id)
        guard files.contains(where: { $0.hasSuffix(".safetensors") }) else {
            throw LocalModelError.downloadFailed("The model repository has no weights.")
        }

        var done = 0
        for path in files {
            let destination = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try await Self.download(choice.id, path: path, to: destination)
            }
            done += 1
            progress = Double(done) / Double(max(files.count, 1))
        }
        return folder
    }

    /// The repository's files that the engine and tokenizer need.
    static func snapshotFiles(_ id: String) async throws -> [String] {
        guard let url = URL(string: "https://huggingface.co/api/models/\(id)") else {
            throw LocalModelError.downloadFailed("Bad model id \(id).")
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw LocalModelError.downloadFailed("Hugging Face did not list \(id).")
        }
        struct Repository: Decodable {
            struct Sibling: Decodable { let rfilename: String }
            let siblings: [Sibling]
        }
        let repository = try JSONDecoder().decode(Repository.self, from: data)
        let wanted = [".safetensors", ".json", ".jinja", ".txt", ".model"]
        return repository.siblings.map(\.rfilename).filter { name in
            !name.hasPrefix(".") && wanted.contains { name.hasSuffix($0) }
        }
    }

    static func download(_ id: String, path: String, to destination: URL) async throws {
        var components = URLComponents(string: "https://huggingface.co/\(id)/resolve/main/\(path)")
        components?.queryItems = [URLQueryItem(name: "download", value: "true")]
        guard let url = components?.url else {
            throw LocalModelError.downloadFailed("Bad file path \(path).")
        }
        let (temporary, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw LocalModelError.downloadFailed("Could not download \(path).")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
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
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .notEnoughMemory(let need, let have):
            String(
                format: "This iPhone has %.1f GB free; the model needs about %.1f GB. Close other apps or pick a smaller model.",
                have, need)
        case .downloadFailed(let what):
            "The model could not be downloaded: \(what)"
        }
    }
}
