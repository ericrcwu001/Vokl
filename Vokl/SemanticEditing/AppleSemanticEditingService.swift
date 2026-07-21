#if canImport(FoundationModels)
import Foundation
import FoundationModels

@available(macOS 26.0, *)
actor AppleSemanticEditingService: SemanticEditingService {
    private struct PreparedGeneration: Sendable {
        let source: String
        let scope: SemanticEditingScope
        let instructions: String
        let prompt: String
        let maximumResponseTokens: Int
    }

    private let model: SystemLanguageModel
    private let chunker: TranscriptChunker
    private var editInProgress = false
    private var editWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        chunker: TranscriptChunker = TranscriptChunker(maximumChunks: 3)
    ) {
        self.model = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        self.chunker = chunker
    }

    static func currentAvailability(for locale: Locale) -> SemanticEditingAvailability {
        let model = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        return availability(of: model, for: locale)
    }

    func availability(for locale: Locale) async -> SemanticEditingAvailability {
        Self.availability(of: model, for: locale)
    }

    func edit(_ request: SemanticEditingRequest) async throws -> String {
        await acquireEditingSlot()
        defer { releaseEditingSlot() }
        return try await withTimeout(seconds: request.timeoutSeconds) { [self] in
            try await self.performEdit(request)
        }
    }

    private func performEdit(_ request: SemanticEditingRequest) async throws -> String {
        let currentAvailability = Self.availability(of: model, for: request.locale)
        guard currentAvailability == .available else {
            if case .unavailable(let reason) = currentAvailability {
                throw SemanticEditingError.unavailable(reason)
            }
            throw SemanticEditingError.unavailable(.unknown)
        }
        guard request.mode.supportsSpecializedEditing(locale: request.locale) else {
            throw SemanticEditingError.unavailable(.unsupportedProfileLocale)
        }

        try Task.checkCancellation()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(
            by: .nanoseconds(Int64(request.timeoutSeconds * 1_000_000_000))
        )
        let maximumSourceTokens = max(256, min(1024, model.contextSize / 4))
        let chunkPlan = try chunker.plan(
            for: request.text,
            maximumEstimatedTokens: maximumSourceTokens
        )
        guard !chunkPlan.chunks.isEmpty else { return request.text }

        // Preflight every call before starting inference so an oversized later
        // chunk cannot leave the user waiting for work that will be discarded.
        var prepared: [PreparedGeneration] = []
        prepared.reserveCapacity(chunkPlan.chunks.count)
        for (index, chunk) in chunkPlan.chunks.enumerated() {
            let scope: SemanticEditingScope = chunkPlan.chunks.count == 1
                ? .wholeDocument
                : .chunk(index: index, count: chunkPlan.chunks.count)
            let envelope = SemanticEditingPromptCatalog.envelope(
                mode: request.mode,
                scope: scope,
                text: chunk.source,
                locale: request.locale,
                removeFillerWords: request.removeFillerWords,
                glossaryTerms: request.glossaryTerms
            )
            let responseTokens = try await responseTokenBudget(
                mode: request.mode,
                instructions: envelope.instructions,
                prompt: envelope.prompt,
                sourceText: chunk.source
            )
            prepared.append(PreparedGeneration(
                source: chunk.source,
                scope: scope,
                instructions: envelope.instructions,
                prompt: envelope.prompt,
                maximumResponseTokens: responseTokens
            ))
        }

        var editedChunks: [String] = []
        editedChunks.reserveCapacity(prepared.count)
        for generation in prepared {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw SemanticEditingError.timedOut }
            let edited = try await generate(generation)
            editedChunks.append(edited)
        }

        return chunkPlan.assemble(editedChunks)
    }

    private func generate(_ generation: PreparedGeneration) async throws -> String {
        let session = LanguageModelSession(
            model: model,
            instructions: generation.instructions
        )
        let response = try await session.respond(
            to: generation.prompt,
            options: GenerationOptions(
                sampling: .greedy,
                maximumResponseTokens: generation.maximumResponseTokens
            )
        )
        // Do not strip output-looking prefixes or tags. They may be legitimate
        // dictated content; unexpected additions are rejected by validation.
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func responseTokenBudget(
        mode: SemanticEditingMode,
        instructions instructionText: String,
        prompt promptText: String,
        sourceText: String
    ) async throws -> Int {
        let contextSize = model.contextSize
        let tokenCounts: (instructions: Int, prompt: Int, source: Int)

        if #available(macOS 26.4, *) {
            do {
                tokenCounts = (
                    instructions: try await model.tokenCount(for: Instructions(instructionText)),
                    prompt: try await model.tokenCount(for: Prompt(promptText)),
                    source: try await model.tokenCount(for: Prompt(sourceText))
                )
            } catch {
                tokenCounts = estimatedTokenCounts(
                    instructions: instructionText,
                    prompt: promptText,
                    source: sourceText
                )
            }
        } else {
            tokenCounts = estimatedTokenCounts(
                instructions: instructionText,
                prompt: promptText,
                source: sourceText
            )
        }

        let safetyMargin = max(256, contextSize / 10)
        let sourceTokens = tokenCounts.source
        let responseMultiplier: Double = mode == .prompt ? 1.25 : 1.15
        let desiredResponse = max(128, Int(ceil(Double(sourceTokens) * responseMultiplier)) + 64)
        let required = tokenCounts.instructions
            + tokenCounts.prompt
            + desiredResponse
            + safetyMargin

        guard required <= contextSize else {
            throw SemanticEditingError.tooLong
        }
        return desiredResponse
    }

    private func estimatedTokenCounts(
        instructions: String,
        prompt: String,
        source: String = ""
    ) -> (instructions: Int, prompt: Int, source: Int) {
        (
            instructions: chunker.estimatedTokenCount(instructions) + 32,
            prompt: chunker.estimatedTokenCount(prompt) + 32,
            source: chunker.estimatedTokenCount(source)
        )
    }

    private func acquireEditingSlot() async {
        if !editInProgress {
            editInProgress = true
            return
        }
        await withCheckedContinuation { continuation in
            editWaiters.append(continuation)
        }
    }

    private func releaseEditingSlot() {
        guard !editWaiters.isEmpty else {
            editInProgress = false
            return
        }
        editWaiters.removeFirst().resume()
    }

    private static func availability(
        of model: SystemLanguageModel,
        for locale: Locale
    ) -> SemanticEditingAvailability {
        switch model.availability {
        case .available:
            return model.supportsLocale(locale)
                ? .available
                : .unavailable(.unsupportedLocale)
        case .unavailable(.deviceNotEligible):
            return .unavailable(.deviceNotEligible)
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable(.appleIntelligenceNotEnabled)
        case .unavailable(.modelNotReady):
            return .unavailable(.modelNotReady)
        @unknown default:
            return .unavailable(.unknown)
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try await operation()
            }
            group.addTask {
                let nanoseconds = UInt64(max(seconds, 0.1) * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
                throw SemanticEditingError.timedOut
            }

            guard let result = try await group.next() else {
                throw SemanticEditingError.timedOut
            }
            return result
        }
    }
}
#endif
