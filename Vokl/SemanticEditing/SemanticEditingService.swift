import Foundation

enum TranscriptionPurpose: Sendable, Equatable {
    case dictation
    case fileImport
}

enum TranscriptionProcessingStage: Sendable, Equatable {
    case idle
    case transcribing
    case deterministicCleanup
    case semanticEditing
    case validating
}

enum SemanticEditingUnavailableReason: Sendable, Equatable {
    case requiresMacOS26
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unsupportedLocale
    case unsupportedProfileLocale
    case unknownLanguage
    case unknown

    var description: String {
        switch self {
        case .requiresMacOS26:
            return "Requires macOS 26 or later"
        case .deviceNotEligible:
            return "This Mac does not support Apple Intelligence"
        case .appleIntelligenceNotEnabled:
            return "Apple Intelligence is not enabled"
        case .modelNotReady:
            return "The on-device language model is not ready"
        case .unsupportedLocale:
            return "The selected language is not supported"
        case .unsupportedProfileLocale:
            return "This editing profile is currently available for English"
        case .unknownLanguage:
            return "The transcript language cannot be determined"
        case .unknown:
            return "The on-device language model is unavailable"
        }
    }
}

enum SemanticEditingAvailability: Sendable, Equatable {
    case available
    case unavailable(SemanticEditingUnavailableReason)
}

enum SemanticEditingOutcome: Sendable, Equatable {
    case disabled
    case notEligible(SemanticEditingUnavailableReason?)
    case edited
    case sanitized(SemanticEditingSanitizationSummary)
    case unchanged
    case fallback(SemanticEditingFallbackReason)
}

struct SemanticEditingSanitizationSummary: Sendable, Equatable {
    let revertedChangeCount: Int
    let reasons: [TranscriptEditValidationError]
    let preservedOriginal: Bool
}

enum SemanticEditingFallbackReason: Sendable, Equatable {
    case unavailable
    case unsupportedProfileLocale
    case oversized
    case deadlineExceeded
    case generationFailed
    case validationFailed(TranscriptEditValidationError)

    var logCode: String {
        switch self {
        case .unavailable: return "unavailable"
        case .unsupportedProfileLocale: return "unsupportedProfileLocale"
        case .oversized: return "oversized"
        case .deadlineExceeded: return "deadlineExceeded"
        case .generationFailed: return "generationFailed"
        case .validationFailed(let reason): return "validationFailed.\(reason.logCode)"
        }
    }

    var userDescription: String {
        switch self {
        case .unavailable: return "editor unavailable"
        case .unsupportedProfileLocale: return "profile unavailable for this language"
        case .oversized: return "transcript too long"
        case .deadlineExceeded: return "editing timed out"
        case .generationFailed: return "editor generation failed"
        case .validationFailed(let reason): return reason.description
        }
    }
}

struct SemanticEditingRequest: Sendable {
    let text: String
    let locale: Locale
    let removeFillerWords: Bool
    let mode: SemanticEditingMode
    let glossaryTerms: [String]
    let timeoutSeconds: TimeInterval

    init(
        text: String,
        locale: Locale,
        removeFillerWords: Bool,
        mode: SemanticEditingMode = .general,
        glossaryTerms: [String] = [],
        timeoutSeconds: TimeInterval = 45
    ) {
        self.text = text
        self.locale = locale
        self.removeFillerWords = removeFillerWords
        self.mode = mode
        self.glossaryTerms = glossaryTerms
        self.timeoutSeconds = timeoutSeconds
    }
}

struct SemanticEditingResponse: Sendable, Equatable {
    /// Candidate text after decoding the model-output transport envelope.
    let text: String
    /// The last raw model candidate, retained for local diagnostics.
    let rawText: String
    let transportDiagnosticCodes: [String]
    let validationPlan: SemanticEditingValidationPlan?

    init(
        text: String,
        rawText: String? = nil,
        transportDiagnosticCodes: [String] = [],
        validationPlan: SemanticEditingValidationPlan? = nil
    ) {
        self.text = text
        self.rawText = rawText ?? text
        self.transportDiagnosticCodes = transportDiagnosticCodes
        self.validationPlan = validationPlan
    }
}

struct SemanticEditingValidationChunk: Sendable, Equatable {
    let source: String
    let candidate: String
    let separatorAfter: String
    let scope: SemanticEditingScope
}

struct SemanticEditingValidationPlan: Sendable, Equatable {
    let leadingSeparator: String
    let chunks: [SemanticEditingValidationChunk]

    var reconstructedSource: String {
        assemble(chunks.map(\.source))
    }

    func assemble(_ values: [String]) -> String {
        guard values.count == chunks.count else { return reconstructedSourceFallback }
        var result = leadingSeparator
        for (value, chunk) in zip(values, chunks) {
            result += value
            result += chunk.separatorAfter
        }
        return result
    }

    private var reconstructedSourceFallback: String {
        var result = leadingSeparator
        for chunk in chunks {
            result += chunk.source
            result += chunk.separatorAfter
        }
        return result
    }
}

struct ProcessedTranscription: Sendable, Equatable {
    let engineText: String
    let deterministicText: String
    let finalText: String
    let semanticEditingOutcome: SemanticEditingOutcome
    let semanticCandidateText: String?
    let semanticEditingMode: SemanticEditingMode?
    let semanticPromptVersion: String?
    let validationReasonCodes: [String]
    let engineConfidence: Float?
}

extension SemanticEditingOutcome {
    var diagnosticCode: String {
        switch self {
        case .disabled: return "disabled"
        case .notEligible(let reason): return "notEligible.\(reason?.description ?? "unknown")"
        case .edited: return "edited"
        case .sanitized(let summary):
            return summary.preservedOriginal ? "fullyRestored" : "partiallyRestored"
        case .unchanged: return "unchanged"
        case .fallback(let reason): return "fallback.\(reason.logCode)"
        }
    }
}

enum TranscriptionOutcome: Sendable, Equatable {
    case transcript(ProcessedTranscription)
    case noSpeech

    var transcript: ProcessedTranscription? {
        guard case .transcript(let transcript) = self else { return nil }
        return transcript
    }
}

enum SemanticEditingError: Error, LocalizedError, Sendable {
    case unavailable(SemanticEditingUnavailableReason)
    case tooLong
    case timedOut
    case validationFailed(TranscriptEditValidationError)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return reason.description
        case .tooLong:
            return "The transcript is too long for safe on-device editing"
        case .timedOut:
            return "On-device editing timed out"
        case .validationFailed(let reason):
            return "Edited transcript validation failed: \(reason.description)"
        }
    }
}

extension SemanticEditingFallbackReason {
    init(error: Error) {
        if let validationError = error as? TranscriptEditValidationError {
            self = .validationFailed(validationError)
            return
        }

        guard let semanticError = error as? SemanticEditingError else {
            self = .generationFailed
            return
        }

        switch semanticError {
        case .unavailable(let reason):
            self = reason == .unsupportedProfileLocale
                ? .unsupportedProfileLocale
                : .unavailable
        case .tooLong:
            self = .oversized
        case .timedOut:
            self = .deadlineExceeded
        case .validationFailed(let reason):
            self = .validationFailed(reason)
        }
    }
}

protocol SemanticEditingService: Sendable {
    func availability(for locale: Locale) async -> SemanticEditingAvailability
    func edit(_ request: SemanticEditingRequest) async throws -> SemanticEditingResponse
}

struct UnavailableSemanticEditingService: SemanticEditingService {
    let reason: SemanticEditingUnavailableReason

    func availability(for locale: Locale) async -> SemanticEditingAvailability {
        .unavailable(reason)
    }

    func edit(_ request: SemanticEditingRequest) async throws -> SemanticEditingResponse {
        throw SemanticEditingError.unavailable(reason)
    }
}

enum SemanticEditingServiceFactory {
    static func makeService() -> any SemanticEditingService {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return AppleSemanticEditingService()
        }
        #endif
        return UnavailableSemanticEditingService(reason: .requiresMacOS26)
    }

    static func currentAvailability(languageCode: String?) -> SemanticEditingAvailability {
        guard let languageCode else {
            return .unavailable(.unknownLanguage)
        }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return AppleSemanticEditingService.currentAvailability(
                for: Locale(identifier: languageCode)
            )
        }
        #endif
        return .unavailable(.requiresMacOS26)
    }
}
