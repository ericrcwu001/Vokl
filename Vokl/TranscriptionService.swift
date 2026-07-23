import Foundation

struct TranscriptionEngineConfiguration: Sendable, Equatable {
    let identifier: String
    let fluidAudioModelVersion: String
    let whisperModelPath: String?

    init(settings: Settings) {
        self.identifier = settings.selectedEngine
        self.fluidAudioModelVersion = settings.fluidAudioModelVersion
        self.whisperModelPath = settings.whisperModelPath
    }
}

@MainActor
class TranscriptionService: ObservableObject {
    typealias EngineFactory = @Sendable (
        TranscriptionEngineConfiguration
    ) async -> any TranscriptionEngine

    static let shared = TranscriptionService()

    @Published private(set) var isTranscribing = false
    @Published private(set) var transcribedText = ""
    @Published private(set) var semanticEditingOutcome: SemanticEditingOutcome?
    @Published private(set) var currentSegment = ""
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Float = 0.0
    @Published private(set) var isConverting = false
    @Published private(set) var conversionProgress: Float = 0.0
    @Published private(set) var processingStage: TranscriptionProcessingStage = .idle

    private var currentEngine: (any TranscriptionEngine)?
    private var loadedEngineConfiguration: TranscriptionEngineConfiguration?
    private var loadingEngineConfiguration: TranscriptionEngineConfiguration?
    private var desiredEngineConfiguration: TranscriptionEngineConfiguration?
    private var transcriptionTask: Task<TranscriptionOutcome, Error>?
    private var activeRequestID: UUID?
    private var activeWhisperPreviewID: UUID?
    private var cancelledRequestIDs: Set<UUID> = []
    private let processingPipeline: TranscriptProcessingPipeline

    private let engineFactory: EngineFactory
    private let idleUnloadNanoseconds: UInt64
    private var engineGeneration = 0
    private var activeEngineLoadID: UUID?
    private var engineConstructionTask: Task<any TranscriptionEngine, Error>?
    private var engineLoadCoordinatorTask: Task<Void, Never>?
    private var engineCleanupTask: Task<Void, Never>?
    private var idleUnloadTask: Task<Void, Never>?
    private var engineLoadRequested = false
    private var lastEngineLoadError: Error?
    private var shouldInvalidateEngineAfterRequest = false
    private var isPreparingForRecording = false

    var hasLoadedEngine: Bool {
        currentEngine != nil
    }

    init(
        processingPipeline: TranscriptProcessingPipeline = TranscriptProcessingPipeline(),
        idleUnloadNanoseconds: UInt64 = 5 * 60 * 1_000_000_000,
        engineFactory: EngineFactory? = nil
    ) {
        self.processingPipeline = processingPipeline
        self.idleUnloadNanoseconds = idleUnloadNanoseconds
        self.engineFactory = engineFactory ?? { configuration in
            if configuration.identifier == "fluidaudio" {
                return FluidAudioEngine(
                    modelVersion: configuration.fluidAudioModelVersion
                )
            }
            return WhisperEngine(modelPath: configuration.whisperModelPath)
        }
    }

    /// Starts loading the selected model while the user is speaking. Repeated
    /// calls share one load and never create parallel model instances.
    func prepareForRecording(settings: Settings = Settings()) {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        selectEngineConfiguration(TranscriptionEngineConfiguration(settings: settings))
        isPreparingForRecording = true
        engineLoadRequested = true
        lastEngineLoadError = nil
        startEngineLoadIfNeeded()
    }

    func cancelRecordingPreparation() {
        isPreparingForRecording = false
        cancelWhisperPreview()
        invalidateEngineNow()
    }

    /// Uses the engine being prepared for the recording to produce optional
    /// live feedback without loading a duplicate Whisper model.
    func transcribeWhisperPreview(samples: [Float], settings: Settings) async throws -> String {
        guard activeRequestID == nil,
              activeWhisperPreviewID == nil,
              isPreparingForRecording else {
            throw TranscriptionError.busy
        }

        let previewID = UUID()
        activeWhisperPreviewID = previewID
        defer {
            if activeWhisperPreviewID == previewID {
                activeWhisperPreviewID = nil
            }
        }

        let engine = try await ensureEngineLoaded(
            configuration: TranscriptionEngineConfiguration(settings: settings)
        )
        try Task.checkCancellation()
        guard activeWhisperPreviewID == previewID,
              isPreparingForRecording,
              let whisperEngine = engine as? WhisperEngine else {
            throw CancellationError()
        }

        return try await whisperEngine.transcribePreview(samples: samples, settings: settings)
    }

    func cancelWhisperPreview() {
        (currentEngine as? WhisperEngine)?.cancelTranscription()
    }

    func cancelTranscription() {
        guard let requestID = activeRequestID else { return }
        cancelledRequestIDs.insert(requestID)
        currentEngine?.cancelTranscription()
        transcriptionTask?.cancel()

        if currentEngine == nil {
            engineLoadRequested = false
            engineConstructionTask?.cancel()
        }

        isTranscribing = false
        isConverting = false
        currentSegment = ""
        progress = 0.0
        processingStage = .idle
    }

    /// Invalidates the selected model without immediately loading its
    /// replacement. The next recording or queued import loads it on demand.
    func reloadEngine() {
        if isTranscribing {
            shouldInvalidateEngineAfterRequest = true
            return
        }
        invalidateEngineNow()
    }

    func reloadModel(with path: String) {
        if AppPreferences.shared.selectedEngine == "whisper" {
            AppPreferences.shared.selectedWhisperModelPath = path
            reloadEngine()
        }
    }

    func unloadEngine() {
        if isTranscribing {
            shouldInvalidateEngineAfterRequest = true
            return
        }
        invalidateEngineNow()
    }

    func transcribeAudio(
        url: URL,
        settings: Settings,
        purpose: TranscriptionPurpose = .fileImport
    ) async throws -> TranscriptionOutcome {
        guard activeRequestID == nil, activeWhisperPreviewID == nil else {
            throw TranscriptionError.busy
        }

        let requestID = UUID()
        activeRequestID = requestID
        cancelledRequestIDs.remove(requestID)
        isPreparingForRecording = false
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        progress = 0.0
        conversionProgress = 0.0
        isConverting = true
        isTranscribing = true
        transcribedText = ""
        semanticEditingOutcome = nil
        currentSegment = ""
        processingStage = .transcribing

        defer {
            if activeRequestID == requestID {
                isTranscribing = false
                isConverting = false
                currentSegment = ""
                if !cancelledRequestIDs.contains(requestID) {
                    progress = 1.0
                }
                processingStage = .idle
                activeRequestID = nil
            }
            cancelledRequestIDs.remove(requestID)
            transcriptionTask = nil

            if shouldInvalidateEngineAfterRequest {
                shouldInvalidateEngineAfterRequest = false
                invalidateEngineNow()
            } else {
                scheduleIdleUnload()
            }
        }

        let engine = try await ensureEngineLoaded(
            configuration: TranscriptionEngineConfiguration(settings: settings)
        )
        guard activeRequestID == requestID,
              !cancelledRequestIDs.contains(requestID) else {
            throw CancellationError()
        }

        if let whisperEngine = engine as? WhisperEngine {
            whisperEngine.onProgressUpdate = { [weak self] newProgress in
                Task { @MainActor in
                    guard let self,
                          self.activeRequestID == requestID,
                          !self.cancelledRequestIDs.contains(requestID) else { return }
                    self.progress = min(newProgress, 0.95)
                }
            }
        } else if let fluidEngine = engine as? FluidAudioEngine {
            fluidEngine.onProgressUpdate = { [weak self] newProgress in
                Task { @MainActor in
                    guard let self,
                          self.activeRequestID == requestID,
                          !self.cancelledRequestIDs.contains(requestID) else { return }
                    self.progress = min(newProgress, 0.95)
                }
            }
        }

        let pipeline = processingPipeline
        let task = Task(priority: .userInitiated) { [weak self] in
            try Task.checkCancellation()

            guard let self,
                  !self.cancelledRequestIDs.contains(requestID),
                  self.activeRequestID == requestID else {
                throw CancellationError()
            }

            let engineTranscript = try await engine.transcribeAudio(url: url, settings: settings)
            let result = try await pipeline.process(
                engineTranscript,
                settings: settings,
                purpose: purpose
            ) { stage in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeRequestID == requestID,
                          !self.cancelledRequestIDs.contains(requestID) else { return }
                    self.processingStage = stage
                    switch stage {
                    case .semanticEditing:
                        self.progress = max(self.progress, 0.96)
                    case .validating:
                        self.progress = max(self.progress, 0.99)
                    default:
                        break
                    }
                }
            }

            try Task.checkCancellation()
            guard !self.cancelledRequestIDs.contains(requestID),
                  self.activeRequestID == requestID else {
                throw CancellationError()
            }
            return result
        }

        transcriptionTask = task

        do {
            let result = try await task.value
            guard activeRequestID == requestID,
                  !cancelledRequestIDs.contains(requestID) else {
                throw CancellationError()
            }
            switch result {
            case .transcript(let transcript):
                transcribedText = transcript.finalText
                semanticEditingOutcome = transcript.semanticEditingOutcome
            case .noSpeech:
                transcribedText = ""
                semanticEditingOutcome = nil
            }
            progress = 1.0
            return result
        } catch is CancellationError {
            throw CancellationError()
        }
    }

    private func ensureEngineLoaded(
        configuration: TranscriptionEngineConfiguration
    ) async throws -> any TranscriptionEngine {
        selectEngineConfiguration(configuration)
        if let currentEngine, loadedEngineConfiguration == configuration {
            return currentEngine
        }

        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        engineLoadRequested = true
        lastEngineLoadError = nil
        startEngineLoadIfNeeded()
        while currentEngine == nil {
            guard let coordinator = engineLoadCoordinatorTask else {
                if let lastEngineLoadError {
                    throw lastEngineLoadError
                }
                startEngineLoadIfNeeded()
                guard engineLoadCoordinatorTask != nil else {
                    throw TranscriptionError.contextInitializationFailed
                }
                continue
            }

            await coordinator.value
            try Task.checkCancellation()

            if let lastEngineLoadError, currentEngine == nil {
                throw lastEngineLoadError
            }
        }

        guard let currentEngine, loadedEngineConfiguration == configuration else {
            throw TranscriptionError.contextInitializationFailed
        }
        return currentEngine
    }

    private func selectEngineConfiguration(
        _ configuration: TranscriptionEngineConfiguration
    ) {
        let loadedMismatch = currentEngine != nil
            && loadedEngineConfiguration != configuration
        let loadingMismatch = engineLoadCoordinatorTask != nil
            && loadingEngineConfiguration != configuration
        if loadedMismatch || loadingMismatch {
            invalidateEngineNow()
        }
        desiredEngineConfiguration = configuration
    }

    private func startEngineLoadIfNeeded() {
        guard engineLoadRequested,
              currentEngine == nil,
              engineLoadCoordinatorTask == nil else { return }

        let configuration = desiredEngineConfiguration
            ?? TranscriptionEngineConfiguration(settings: Settings())
        let generation = engineGeneration
        let loadID = UUID()
        let previousCleanup = engineCleanupTask
        let factory = engineFactory

        activeEngineLoadID = loadID
        loadingEngineConfiguration = configuration
        isLoading = true

        let construction = Task.detached(priority: .userInitiated) {
            if let previousCleanup {
                await previousCleanup.value
            }
            try Task.checkCancellation()

            let engine = await factory(configuration)
            do {
                try await engine.initialize()
                try Task.checkCancellation()
                return engine
            } catch {
                await engine.releaseResources()
                throw error
            }
        }
        engineConstructionTask = construction

        engineLoadCoordinatorTask = Task { @MainActor [weak self] in
            let result = await construction.result
            guard let self else {
                if case .success(let engine) = result {
                    await engine.releaseResources()
                }
                return
            }
            self.completeEngineLoad(
                result,
                configuration: configuration,
                generation: generation,
                loadID: loadID
            )
        }
    }

    private func completeEngineLoad(
        _ result: Result<any TranscriptionEngine, Error>,
        configuration: TranscriptionEngineConfiguration,
        generation: Int,
        loadID: UUID
    ) {
        guard activeEngineLoadID == loadID else {
            if case .success(let engine) = result {
                enqueueCleanup(of: engine)
            }
            return
        }

        activeEngineLoadID = nil
        engineConstructionTask = nil
        engineLoadCoordinatorTask = nil
        loadingEngineConfiguration = nil
        isLoading = false

        guard generation == engineGeneration,
              engineLoadRequested,
              desiredEngineConfiguration == configuration else {
            if case .success(let engine) = result {
                enqueueCleanup(of: engine)
            }
            startEngineLoadIfNeeded()
            return
        }

        switch result {
        case .success(let engine):
            currentEngine = engine
            loadedEngineConfiguration = configuration
            engineLoadRequested = false
            lastEngineLoadError = nil
            if !isPreparingForRecording {
                scheduleIdleUnload()
            }
        case .failure(let error):
            engineLoadRequested = false
            lastEngineLoadError = error
            print("Failed to load transcription engine: \(error)")
        }
    }

    private func invalidateEngineNow() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        isPreparingForRecording = false
        engineGeneration &+= 1
        engineLoadRequested = false
        lastEngineLoadError = nil
        engineConstructionTask?.cancel()

        if let currentEngine {
            self.currentEngine = nil
            loadedEngineConfiguration = nil
            enqueueCleanup(of: currentEngine)
        }

        if engineLoadCoordinatorTask == nil {
            isLoading = false
        }
    }

    private func enqueueCleanup(of engine: any TranscriptionEngine) {
        let previousCleanup = engineCleanupTask
        engineCleanupTask = Task.detached(priority: .utility) {
            if let previousCleanup {
                await previousCleanup.value
            }
            await engine.releaseResources()
        }
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        guard currentEngine != nil,
              !isTranscribing,
              !isPreparingForRecording else { return }

        let delay = idleUnloadNanoseconds
        idleUnloadTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }

            guard let self, !self.isTranscribing else { return }
            self.idleUnloadTask = nil
            self.invalidateEngineNow()
        }
    }
}

enum TranscriptionError: Error {
    case contextInitializationFailed
    case audioConversionFailed
    case processingFailed
    case busy
}
