import Foundation
import AVFoundation

enum TranscriptLocaleProvenance: Sendable, Equatable {
    case explicit
    case translated
    case engineKnown
    case unknown
}

struct EngineTranscriptTokenEvidence: Sendable, Equatable {
    let token: String
    let confidence: Float
    let startTime: TimeInterval
    let endTime: TimeInterval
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
