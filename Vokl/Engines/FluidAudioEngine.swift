import Foundation
import AVFoundation
import FluidAudio
import NaturalLanguage

class FluidAudioEngine: TranscriptionEngine {
    var engineName: String { "FluidAudio" }

    private let configuredModelVersion: String?
    
    private var asrManager: AsrManager?
    private var loadedModelIsEnglishOnly = false
    private var isCancelled = false
    private var progressTask: Task<Void, Never>?
    
    var onProgressUpdate: ((Float) -> Void)?
    
    var isModelLoaded: Bool {
        asrManager != nil
    }

    init(modelVersion: String? = nil) {
        self.configuredModelVersion = modelVersion
    }
    
    func initialize() async throws {
        let versionString = configuredModelVersion
            ?? AppPreferences.shared.fluidAudioModelVersion
        let version: AsrModelVersion = versionString == "v2" ? .v2 : .v3
        
        let models = try await AsrModels.downloadAndLoad(version: version)
        let manager = AsrManager(
            config: ASRConfig(
                parallelChunkConcurrency: 1,
                streamingEnabled: true
            )
        )
        try await manager.loadModels(models)
        
        asrManager = manager
        loadedModelIsEnglishOnly = versionString == "v2"
    }
    
    func transcribeAudio(url: URL, settings: Settings) async throws -> EngineTranscript {
        guard let asrManager = asrManager else {
            throw TranscriptionError.contextInitializationFailed
        }
        
        isCancelled = false
        
        // Notify start
        onProgressUpdate?(0.02)
        
        guard !isCancelled else {
            throw CancellationError()
        }
        
        // Start progress monitoring task using FluidAudio's transcriptionProgressStream
        let onProgress = onProgressUpdate
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            guard let self = self else { return }
            
            do {
                // Get the real progress stream from FluidAudio
                let progressStream = await asrManager.transcriptionProgressStream
                
                for try await progress in progressStream {
                    guard !Task.isCancelled, !self.isCancelled else { break }
                    
                    // FluidAudio reports 0.0-1.0, we map to 0.05-0.95
                    let scaledProgress = 0.05 + Float(progress) * 0.90
                    
                    await MainActor.run {
                        onProgress?(scaledProgress)
                    }
                }
            } catch {
                // Stream finished or error
            }
        }
        
        defer {
            progressTask?.cancel()
            progressTask = nil
        }
        
        // Perform actual transcription - FluidAudio will emit progress automatically
        // FluidAudio 0.15.x requires an explicit decoder state per transcription.
        var decoderState = try TdtDecoderState(decoderLayers: await asrManager.decoderLayerCount)
        let result: ASRResult
        do {
            let languageCode = Locale(identifier: settings.selectedLanguage)
                .language.languageCode?.identifier
            let languageHint = settings.selectedLanguage == "auto"
                ? nil
                : languageCode.flatMap(Language.init(rawValue:))
            result = try await asrManager.transcribe(
                url,
                decoderState: &decoderState,
                language: languageHint
            )
        } catch {
            await asrManager.reset()
            throw error
        }
        // FluidAudio intentionally caches reusable MLMultiArray instances.
        // Drop those request-sized buffers while retaining the model weights.
        await asrManager.reset()
        
        guard !isCancelled else {
            throw CancellationError()
        }
        
        // Finalize
        onProgressUpdate?(0.95)
        
        var processedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if settings.shouldApplyAsianAutocorrect && !processedText.isEmpty {
            processedText = AutocorrectWrapper.format(processedText)
        }
        
        onProgressUpdate?(1.0)
        
        let languageMetadata = Self.resolvedLanguageMetadata(
            text: processedText,
            settings: settings,
            loadedModelIsEnglishOnly: loadedModelIsEnglishOnly
        )
        return EngineTranscript(
            text: processedText,
            detectedSpeech: !processedText.isEmpty,
            outputLanguageCode: languageMetadata.code,
            localeProvenance: languageMetadata.provenance,
            confidence: result.confidence,
            tokenEvidence: result.tokenTimings?.map {
                EngineTranscriptTokenEvidence(
                    token: $0.token,
                    confidence: $0.confidence,
                    startTime: $0.startTime,
                    endTime: $0.endTime
                )
            } ?? []
        )
    }

    static func resolvedLanguageMetadata(
        text: String,
        settings: Settings,
        loadedModelIsEnglishOnly: Bool
    ) -> (code: String?, provenance: TranscriptLocaleProvenance) {
        if loadedModelIsEnglishOnly {
            return ("en", .engineKnown)
        }
        if settings.selectedLanguage != "auto" {
            let code = Locale(identifier: settings.selectedLanguage)
                .language.languageCode?.identifier
            return (code ?? settings.selectedLanguage, .explicit)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, .unknown)
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage else {
            return (nil, .unknown)
        }
        return (language.rawValue, .textInferred)
    }
    
    func cancelTranscription() {
        isCancelled = true
        progressTask?.cancel()
        progressTask = nil
    }

    func releaseResources() async {
        cancelTranscription()
        if let asrManager {
            await asrManager.cleanup()
        }
        asrManager = nil
        loadedModelIsEnglishOnly = false
    }
    
    func getSupportedLanguages() -> [String] {
        let versionString = AppPreferences.shared.fluidAudioModelVersion
        if versionString == "v2" {
            return ["en"]
        }
        return ["en", "de", "es", "fr", "it", "pt", "ru", "pl", "nl", "tr", "cs", "ar", "zh", "ja", "hu", "fi", "hr", "sk", "sr", "sl", "uk", "ca", "da", "el", "bg"]
    }
}
