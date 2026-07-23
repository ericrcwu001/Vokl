import Foundation
import AVFoundation

enum TranscriptLocaleProvenance: Sendable, Equatable {
    case explicit
    case translated
    case engineKnown
    /// Inferred from finalized transcript text rather than emitted by the ASR
    /// engine. This is useful display metadata but is not authoritative enough
    /// to activate language-specific semantic cleanup.
    case textInferred
    case unknown

    var permitsLanguageSpecificSemanticEditing: Bool {
        switch self {
        case .explicit, .translated, .engineKnown:
            return true
        case .textInferred, .unknown:
            return false
        }
    }
}

struct EngineTranscriptTokenEvidence: Sendable, Equatable {
    let token: String
    let confidence: Float
    let startTime: TimeInterval
    let endTime: TimeInterval
    /// Reserved for engines that expose real recognition alternatives. Empty
    /// for current Whisper and FluidAudio adapters; empty evidence never grants
    /// an engine-backed correction.
    let alternatives: [String]

    init(
        token: String,
        confidence: Float,
        startTime: TimeInterval,
        endTime: TimeInterval,
        alternatives: [String] = []
    ) {
        self.token = token
        self.confidence = confidence
        self.startTime = startTime
        self.endTime = endTime
        self.alternatives = alternatives
    }
}

struct EngineTranscript: Sendable, Equatable {
    let text: String
    let detectedSpeech: Bool
    let outputLanguageCode: String?
    let localeProvenance: TranscriptLocaleProvenance
    let confidence: Float?
    let tokenEvidence: [EngineTranscriptTokenEvidence]

    init(
        text: String,
        detectedSpeech: Bool,
        outputLanguageCode: String?,
        localeProvenance: TranscriptLocaleProvenance,
        confidence: Float? = nil,
        tokenEvidence: [EngineTranscriptTokenEvidence] = []
    ) {
        self.text = text
        self.detectedSpeech = detectedSpeech
        self.outputLanguageCode = outputLanguageCode
        self.localeProvenance = localeProvenance
        self.confidence = confidence
        self.tokenEvidence = tokenEvidence
    }
}

protocol TranscriptionEngine: AnyObject {
    var isModelLoaded: Bool { get }
    var engineName: String { get }

    func initialize() async throws
    func transcribeAudio(url: URL, settings: Settings) async throws -> EngineTranscript
    func cancelTranscription()
    func releaseResources() async
    func getSupportedLanguages() -> [String]
}
