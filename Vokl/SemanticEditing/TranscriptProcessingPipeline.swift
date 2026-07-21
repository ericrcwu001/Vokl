import Foundation
import OSLog

struct TranscriptProcessingPipeline: Sendable {
    private static let logger = Logger(
        subsystem: "ru.starmel.Vokl",
        category: "SemanticEditing"
    )

    private let semanticEditingService: any SemanticEditingService
    private let validator: TranscriptEditValidator

    init(
        semanticEditingService: any SemanticEditingService = SemanticEditingServiceFactory.makeService(),
        validator: TranscriptEditValidator = TranscriptEditValidator()
    ) {
        self.semanticEditingService = semanticEditingService
        self.validator = validator
    }

    func process(
        _ transcript: EngineTranscript,
        settings: Settings,
        purpose: TranscriptionPurpose,
        onStageChange: @escaping @Sendable (TranscriptionProcessingStage) -> Void = { _ in }
    ) async throws -> TranscriptionOutcome {
        guard transcript.detectedSpeech, !transcript.text.isEmpty else {
            return .noSpeech
        }

        try Task.checkCancellation()
        onStageChange(.deterministicCleanup)

        let deterministicText: String
        let shouldRunDeterministicFillerCleanup = settings.removeFillerWords
            && !(settings.semanticEditingEnabled
                && settings.semanticEditingMode != .general
                && purpose == .dictation)
        if shouldRunDeterministicFillerCleanup,
           let languageCode = transcript.outputLanguageCode {
            deterministicText = TranscriptCleanupService.shared.clean(
                transcript.text,
                languageCode: languageCode
            )
        } else {
            deterministicText = transcript.text
        }

        guard settings.semanticEditingEnabled else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .disabled
            ))
        }

        guard purpose == .dictation, !settings.showTimestamps else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(nil)
            ))
        }

        guard let languageCode = transcript.outputLanguageCode,
              transcript.localeProvenance != .unknown else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(.unknownLanguage)
            ))
        }

        let locale = Locale(identifier: languageCode)
        guard settings.semanticEditingMode.supportsSpecializedEditing(locale: locale) else {
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(.unsupportedProfileLocale)
            ))
        }

        let availability = await semanticEditingService.availability(for: locale)
        guard availability == .available else {
            let reason: SemanticEditingUnavailableReason?
            if case .unavailable(let unavailableReason) = availability {
                reason = unavailableReason
            } else {
                reason = nil
            }
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .notEligible(reason)
            ))
        }

        var editingResponseForFallback: SemanticEditingResponse?
        do {
            try Task.checkCancellation()
            onStageChange(.semanticEditing)
            let editingResponse = try await semanticEditingService.edit(
                SemanticEditingRequest(
                    text: deterministicText,
                    locale: locale,
                    removeFillerWords: settings.removeFillerWords,
                    mode: settings.semanticEditingMode,
                    glossaryTerms: settings.semanticEditingGlossary
                )
            )
            editingResponseForFallback = editingResponse
            if !editingResponse.transportDiagnosticCodes.isEmpty {
                Self.logger.notice(
                    "Semantic editing transport diagnostics: \(editingResponse.transportDiagnosticCodes.joined(separator: ","), privacy: .public)"
                )
            }

            try Task.checkCancellation()
            onStageChange(.validating)
            let validation = try validate(
                source: deterministicText,
                response: editingResponse,
                mode: settings.semanticEditingMode,
                locale: locale,
                removeFillerWords: settings.removeFillerWords,
                glossaryTerms: settings.semanticEditingGlossary
            )

            if validation.wasSanitized {
                let reasonCodes = validation.reasonCounts
                    .map { "\($0.reason.logCode)=\($0.count)" }
                    .joined(separator: ",")
                Self.logger.notice(
                    "Semantic editing restored \(validation.revertedChangeCount, privacy: .public) unsafe change(s): \(reasonCodes, privacy: .public)"
                )
            }

            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: validation.text,
                outcome: validation.wasSanitized
                    ? .sanitized(SemanticEditingSanitizationSummary(
                        revertedChangeCount: validation.revertedChangeCount,
                        reasons: validation.reasons,
                        preservedOriginal: validation.text == deterministicText
                    ))
                    : (validation.text == deterministicText ? .unchanged : .edited),
                semanticCandidateText: editingResponse.rawText,
                semanticEditingMode: settings.semanticEditingMode,
                semanticPromptVersion: SemanticEditingPromptCatalog.version(
                    for: settings.semanticEditingMode
                ),
                validationReasonCodes: editingResponse.transportDiagnosticCodes
                    + validation.reasonCounts.flatMap { reasonCount in
                        Array(repeating: reasonCount.reason.logCode, count: reasonCount.count)
                    }
            ))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = SemanticEditingFallbackReason(error: error)
            Self.logger.error(
                "Semantic editing fell back: \(reason.logCode, privacy: .public)"
            )
            return .transcript(result(
                transcript,
                deterministicText: deterministicText,
                finalText: deterministicText,
                outcome: .fallback(reason),
                semanticCandidateText: editingResponseForFallback?.rawText,
                semanticEditingMode: settings.semanticEditingMode,
                semanticPromptVersion: SemanticEditingPromptCatalog.version(
                    for: settings.semanticEditingMode
                ),
                validationReasonCodes: editingResponseForFallback?
                    .transportDiagnosticCodes ?? []
            ))
        }
    }

    private func result(
        _ transcript: EngineTranscript,
        deterministicText: String,
        finalText: String,
        outcome: SemanticEditingOutcome,
        semanticCandidateText: String? = nil,
        semanticEditingMode: SemanticEditingMode? = nil,
        semanticPromptVersion: String? = nil,
        validationReasonCodes: [String] = []
    ) -> ProcessedTranscription {
        ProcessedTranscription(
            engineText: transcript.text,
            deterministicText: deterministicText,
            finalText: finalText,
            semanticEditingOutcome: outcome,
            semanticCandidateText: semanticCandidateText,
            semanticEditingMode: semanticEditingMode,
            semanticPromptVersion: semanticPromptVersion,
            validationReasonCodes: validationReasonCodes,
            engineConfidence: transcript.confidence
        )
    }

    private func validate(
        source: String,
        response: SemanticEditingResponse,
        mode: SemanticEditingMode,
        locale: Locale,
        removeFillerWords: Bool,
        glossaryTerms: [String]
    ) throws -> TranscriptEditValidationResult {
        guard let plan = response.validationPlan else {
            return try validator.validateAndSanitize(
                source: source,
                candidate: response.text,
                mode: mode,
                locale: locale,
                removeFillerWords: removeFillerWords,
                glossaryTerms: glossaryTerms
            )
        }
        guard plan.reconstructedSource == source,
              plan.assemble(plan.chunks.map(\.candidate)) == response.text else {
            throw TranscriptEditValidationError.unsafeSubstitution
        }

        var editedChunks: [String] = []
        var revertedChangeCount = 0
        var orderedReasons: [TranscriptEditValidationError] = []
        var reasonCounts: [String: Int] = [:]

        for chunk in plan.chunks {
            do {
                let result = try validator.validateAndSanitize(
                    source: chunk.source,
                    candidate: chunk.candidate,
                    mode: mode,
                    locale: locale,
                    scope: chunk.scope,
                    removeFillerWords: removeFillerWords,
                    glossaryTerms: glossaryTerms
                )
                editedChunks.append(result.text)
                revertedChangeCount += result.revertedChangeCount
                for reasonCount in result.reasonCounts {
                    let code = reasonCount.reason.logCode
                    if reasonCounts[code] == nil {
                        orderedReasons.append(reasonCount.reason)
                    }
                    reasonCounts[code, default: 0] += reasonCount.count
                }
            } catch let reason as TranscriptEditValidationError {
                // A catastrophic candidate in one chunk must not discard
                // independently validated edits in other chunks.
                editedChunks.append(chunk.source)
                revertedChangeCount += 1
                let code = reason.logCode
                if reasonCounts[code] == nil {
                    orderedReasons.append(reason)
                }
                reasonCounts[code, default: 0] += 1
            }
        }

        let combinedReasonCounts = orderedReasons.map { reason in
            TranscriptEditValidationReasonCount(
                reason: reason,
                count: reasonCounts[reason.logCode, default: 0]
            )
        }
        return TranscriptEditValidationResult(
            text: plan.assemble(editedChunks),
            revertedChangeCount: revertedChangeCount,
            reasons: combinedReasonCounts.map(\.reason),
            reasonCounts: combinedReasonCounts
        )
    }
}
