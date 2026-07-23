import Combine
import Foundation

enum RecordingState: Equatable {
    case idle
    case connecting
    case recording
    case decoding
    case editing
    case busy
}

enum RecordingOrigin: Equatable {
    case mainWindow
    case shortcut
}

struct RecordingTerminalEvent: Equatable {
    enum EditingResult: Equatable {
        case none
        case partiallyRestored(Int)
        case fullyRestored(Int)
        case skipped(String)
    }

    enum Kind: Equatable {
        case completed(editingResult: EditingResult)
        case noSpeech
        case failed(String)
        case cancelled
    }

    let id: UUID
    let kind: Kind
}

enum RecordingCancellationResolution: Equatable {
    case committed
    case absentAfterProducerFinished
    case alreadyTerminal(RecordingStatus)

    var permitsCanceledTerminal: Bool {
        switch self {
        case .committed, .absentAfterProducerFinished:
            return true
        case .alreadyTerminal(let status):
            return status == .canceled
        }
    }
}

/// Orders cancellation persistence against the task that can create/update the
/// row. Absence is proof only after that producer has fully stopped.
enum RecordingCancellationGate {
    static func resolve(
        persist: () async throws -> DurableRecordingCancellationResult,
        waitForProducer: () async -> Void
    ) async throws -> RecordingCancellationResolution {
        let initial: DurableRecordingCancellationResult
        do {
            initial = try await persist()
        } catch {
            await waitForProducer()
            throw error
        }

        await waitForProducer()
        switch initial {
        case .committed:
            return .committed
        case .alreadyTerminal(let status):
            return .alreadyTerminal(status)
        case .absent:
            switch try await persist() {
            case .committed:
                return .committed
            case .absent:
                return .absentAfterProducerFinished
            case .alreadyTerminal(let status):
                return .alreadyTerminal(status)
            }
        }
    }
}

@MainActor
final class RecordingCoordinator: ObservableObject {
    static let shared = RecordingCoordinator()

    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var isBlinking = false
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var partialTranscript = ""
    @Published private(set) var terminalEvent: RecordingTerminalEvent?
    @Published private(set) var activeSemanticEditingMode: SemanticEditingMode?

    private struct Session {
        let id: UUID
        let origin: RecordingOrigin
        let startedAt: Date
        let settings: Settings
        let deliveryContext: TranscriptDeliveryContext
    }

    private let recorder: AudioRecorder
    private let transcriptionService: TranscriptionService
    private let transcriptionQueue: TranscriptionQueue
    private let recordingStore: RecordingStore
    private let deliveryService: TranscriptDeliveryService

    private var activeSession: Session?
    private var processingTask: Task<Void, Never>?
    private var fluidAudioLiveTranscriber: FluidAudioLiveTranscriber?
    private var whisperLiveTranscriber: WhisperLiveTranscriber?
    private var liveSetupTask: Task<Void, Never>?
    private var liveStopTask: Task<Void, Never>?
    private var sessionDrainWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var blinkTimer: Timer?
    private var durationTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    var isActive: Bool {
        activeSession != nil
    }

    var isRecording: Bool {
        guard activeSession != nil else { return false }
        return state == .connecting || state == .recording
    }

    var isTranscriptionBusy: Bool {
        transcriptionService.isTranscribing || transcriptionQueue.isProcessing
    }

    /// Regeneration reuses the recording ID, so it must not begin until the
    /// dictation producer that owns that ID has fully stopped and performed
    /// its last durable transition.
    func waitForSessionDrain(_ recordingID: UUID) async {
        guard activeSession?.id == recordingID else { return }
        await withCheckedContinuation { continuation in
            sessionDrainWaiters[recordingID, default: []].append(continuation)
        }
    }

    private init() {
        self.recorder = .shared
        self.transcriptionService = .shared
        self.transcriptionQueue = .shared
        self.recordingStore = .shared
        self.deliveryService = TranscriptDeliveryService()

        recorder.$isConnecting
            .receive(on: RunLoop.main)
            .sink { [weak self] isConnecting in
                guard let self, self.activeSession != nil, isConnecting else { return }
                self.state = .connecting
                self.stopBlinking()
            }
            .store(in: &cancellables)

        recorder.$isRecording
            .receive(on: RunLoop.main)
            .sink { [weak self] isRecording in
                guard let self, self.activeSession != nil else { return }
                if isRecording, self.state == .connecting || self.state == .recording {
                    self.state = .recording
                    self.startBlinking()
                    self.startDurationTimer()
                }
            }
            .store(in: &cancellables)

        transcriptionService.$processingStage
            .receive(on: RunLoop.main)
            .sink { [weak self] stage in
                guard let self, self.activeSession != nil else { return }
                switch stage {
                case .semanticEditing, .validating:
                    if self.state == .decoding || self.state == .editing {
                        self.state = .editing
                    }
                case .transcribing, .deterministicCleanup:
                    if self.state == .decoding || self.state == .editing {
                        self.state = .decoding
                    }
                case .idle:
                    break
                }
            }
            .store(in: &cancellables)
    }

    @discardableResult
    func start(
        origin: RecordingOrigin,
        semanticEditingOverride: SemanticEditingSessionOverride? = nil
    ) -> Bool {
        guard activeSession == nil else { return false }
        guard !isTranscriptionBusy else {
            showBusyState()
            return false
        }

        terminalEvent = nil
        var settings = Settings()
        if let semanticEditingOverride {
            settings.semanticEditingEnabled = semanticEditingOverride.enabled
            settings.semanticEditingMode = semanticEditingOverride.mode
        }
        let session = Session(
            id: UUID(),
            origin: origin,
            startedAt: Date(),
            settings: settings,
            deliveryContext: deliveryService.captureContext()
        )
        activeSession = session
        activeSemanticEditingMode = settings.semanticEditingEnabled
            ? settings.semanticEditingMode
            : nil
        recordingDuration = 0
        partialTranscript = ""
        transcriptionService.prepareForRecording(settings: settings)
        startLivePreview(for: session)

        if MicrophoneService.shared.isActiveMicrophoneRequiresConnection() {
            state = .connecting
        } else {
            state = .recording
            startBlinking()
            startDurationTimer()
        }

        Task.detached { [recorder] in
            recorder.startRecording()
        }
        return true
    }

    func stop() {
        guard let session = activeSession,
              state == .recording || state == .connecting else { return }

        state = .decoding
        stopBlinking()
        stopDurationTimer()
        let duration = recordingDuration

        guard let temporaryURL = recorder.stopRecording() else {
            let liveStopTask = stopLivePreview()
            processingTask?.cancel()
            processingTask = Task { [weak self] in
                await liveStopTask?.value
                guard let self, !Task.isCancelled else { return }
                self.transcriptionService.cancelRecordingPreparation()
                self.finishSession(session, kind: .cancelled)
            }
            return
        }

        processingTask?.cancel()
        let liveStopTask = stopLivePreview()
        processingTask = Task { [weak self] in
            await liveStopTask?.value
            guard !Task.isCancelled else { return }
            guard let self else { return }
            await self.process(session: session, temporaryURL: temporaryURL, duration: duration)
        }
    }

    func cancel() {
        guard let session = activeSession else { return }
        let taskBeingCancelled = processingTask
        taskBeingCancelled?.cancel()
        state = .decoding
        stopBlinking()
        stopDurationTimer()
        let liveStopTask = stopLivePreview()

        let wasTranscribing = transcriptionService.isTranscribing
        if wasTranscribing {
            transcriptionService.cancelTranscription()
        } else {
            recorder.cancelRecording()
        }

        processingTask = Task { [weak self] in
            await liveStopTask?.value
            guard let self else { return }
            if !wasTranscribing {
                self.transcriptionService.cancelRecordingPreparation()
            }
            do {
                let resolution = try await RecordingCancellationGate.resolve(
                    persist: {
                        try await self.recordingStore.cancelRecordingDurably(session.id)
                    },
                    waitForProducer: {
                        await taskBeingCancelled?.value
                    }
                )
                guard self.activeSession?.id == session.id else { return }
                if resolution.permitsCanceledTerminal {
                    self.finishSession(session, kind: .cancelled)
                } else if case .alreadyTerminal(let status) = resolution {
                    self.finishSessionForExistingTerminalStatus(session, status: status)
                }
            } catch {
                guard self.activeSession?.id == session.id else { return }
                self.finishSession(
                    session,
                    kind: .failed("Could not save cancellation: \(error.localizedDescription)")
                )
            }
        }
    }

    private func process(session: Session, temporaryURL: URL, duration: TimeInterval) async {
        let fileName = Recording.fileName(for: session.id)
        let recording = Recording(
            id: session.id,
            timestamp: session.startedAt,
            fileName: fileName,
            transcription: "",
            duration: duration,
            status: .transcribing,
            progress: 0,
            sourceFileURL: Recording.recordingsDirectory.appendingPathComponent(fileName).path,
            transcriptionPurpose: TranscriptionPurpose.dictation.persistedValue,
            settingsSnapshot: try? JSONEncoder().encode(
                TranscriptionSettingsSnapshot(settings: session.settings)
            )
        )

        do {
            try recorder.moveTemporaryRecording(from: temporaryURL, to: recording.url)
            try await recordingStore.addRecordingSync(recording)

            let outcome = try await transcriptionService.transcribeAudio(
                url: recording.url,
                settings: session.settings,
                purpose: .dictation
            )
            try Task.checkCancellation()
            guard activeSession?.id == session.id else { return }

            switch outcome {
            case .transcript(let transcript):
                guard await recordingStore.updateRecordingProgressOnlySync(
                    session.id,
                    transcription: transcript.finalText,
                    progress: 1,
                    status: .completed,
                    processedTranscription: transcript
                ) != nil else {
                    finishSession(session, kind: .cancelled)
                    return
                }
                if session.origin == .shortcut {
                    deliveryService.deliver(
                        transcript.finalText,
                        context: session.deliveryContext
                    )
                }
                let editingResult: RecordingTerminalEvent.EditingResult
                switch transcript.semanticEditingOutcome {
                case .fallback(let reason):
                    editingResult = .skipped(reason.userDescription)
                case .notEligible(let reason):
                    editingResult = session.settings.semanticEditingEnabled
                        ? .skipped(reason?.description ?? "editor unavailable")
                        : .none
                case .sanitized(let summary):
                    if summary.preservedOriginal {
                        editingResult = .fullyRestored(summary.revertedChangeCount)
                    } else {
                        editingResult = .partiallyRestored(summary.revertedChangeCount)
                    }
                case .degraded(let reason):
                    switch reason {
                    case .residualWork:
                        editingResult = .skipped("some requested cleanup remains")
                    case .partialChunkFailure:
                        editingResult = .skipped("some editing chunks used the safe fallback")
                    case .baselineOnly:
                        editingResult = .skipped("baseline cleanup applied")
                    }
                case .disabled, .edited, .unchangedClean, .unchanged:
                    editingResult = .none
                }
                finishSession(
                    session,
                    kind: .completed(editingResult: editingResult)
                )

            case .noSpeech:
                guard await recordingStore.updateRecordingProgressOnlySync(
                    session.id,
                    transcription: "",
                    progress: 1,
                    status: .completed
                ) != nil else {
                    finishSession(session, kind: .cancelled)
                    return
                }
                finishSession(session, kind: .noSpeech)
            }
        } catch is CancellationError {
            await finishCancellationAfterProducerStopped(session)
        } catch {
            if Task.isCancelled {
                await finishCancellationAfterProducerStopped(session)
                return
            }
            if FileManager.default.fileExists(atPath: recording.url.path) {
                await recordingStore.updateRecordingProgressOnlySync(
                    session.id,
                    transcription: "Failed to transcribe: \(error.localizedDescription)",
                    progress: 0,
                    status: .failed
                )
            } else {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
            finishSession(session, kind: .failed(error.localizedDescription))
        }
    }

    private func finishCancellationAfterProducerStopped(_ session: Session) async {
        do {
            switch try await recordingStore.cancelRecordingDurably(session.id) {
            case .committed, .absent:
                // This method is called from the producer's terminal catch, so
                // no future row creation is possible after an absent result.
                finishSession(session, kind: .cancelled)
            case .alreadyTerminal(let status):
                finishSessionForExistingTerminalStatus(session, status: status)
            }
        } catch {
            finishSession(
                session,
                kind: .failed("Could not save cancellation: \(error.localizedDescription)")
            )
        }
    }

    private func finishSessionForExistingTerminalStatus(
        _ session: Session,
        status: RecordingStatus
    ) {
        switch status {
        case .completed:
            finishSession(session, kind: .completed(editingResult: .none))
        case .failed:
            finishSession(session, kind: .failed("Transcription already failed"))
        case .canceled:
            finishSession(session, kind: .cancelled)
        case .pending, .converting, .transcribing:
            finishSession(session, kind: .failed("Cancellation transition was rejected"))
        }
    }

    private func finishSession(_ session: Session, kind: RecordingTerminalEvent.Kind) {
        guard activeSession?.id == session.id else { return }
        processingTask = nil
        stopBlinking()
        stopDurationTimer()
        recordingDuration = 0
        partialTranscript = ""
        activeSession = nil
        activeSemanticEditingMode = nil
        liveStopTask = nil
        state = .idle
        terminalEvent = RecordingTerminalEvent(id: session.id, kind: kind)
        let waiters = sessionDrainWaiters.removeValue(forKey: session.id) ?? []
        waiters.forEach { $0.resume() }
    }

    private func startLivePreview(for session: Session) {
        let selectedEngine = session.settings.selectedEngine
        guard selectedEngine == "fluidaudio" || selectedEngine == "whisper" else {
            recorder.setAudioBufferHandler(nil)
            return
        }

        if selectedEngine == "fluidaudio" {
            let transcriber = FluidAudioLiveTranscriber()
            fluidAudioLiveTranscriber = transcriber
            liveSetupTask = Task {
                do {
                    try await transcriber.start { partial in
                        Task { @MainActor in
                            let coordinator = RecordingCoordinator.shared
                            guard coordinator.activeSession?.id == session.id else { return }
                            coordinator.partialTranscript = partial
                        }
                    }
                } catch {
                    await transcriber.cancel()
                }
            }

            recorder.setAudioBufferHandler { buffer in
                Task {
                    await transcriber.append(buffer)
                }
            }
            return
        }

        let settings = session.settings
        let service = transcriptionService
        let transcriber = WhisperLiveTranscriber(
            inference: { samples in
                try await service.transcribeWhisperPreview(samples: samples, settings: settings)
            },
            cancelInference: {
                await service.cancelWhisperPreview()
            },
            onPartial: { partial in
                Task { @MainActor in
                    let coordinator = RecordingCoordinator.shared
                    guard coordinator.activeSession?.id == session.id else { return }
                    coordinator.partialTranscript = partial
                }
            }
        )
        whisperLiveTranscriber = transcriber
        recorder.setAudioBufferHandler { buffer in
            Task {
                await transcriber.append(buffer)
            }
        }
    }

    private func stopLivePreview() -> Task<Void, Never>? {
        recorder.setAudioBufferHandler(nil)
        liveSetupTask?.cancel()
        liveSetupTask = nil
        if let liveStopTask { return liveStopTask }

        let fluidAudioTranscriber = fluidAudioLiveTranscriber
        let whisperTranscriber = whisperLiveTranscriber
        fluidAudioLiveTranscriber = nil
        whisperLiveTranscriber = nil

        guard fluidAudioTranscriber != nil || whisperTranscriber != nil else { return nil }
        let task = Task {
            if let fluidAudioTranscriber {
                await fluidAudioTranscriber.cancel()
            }
            if let whisperTranscriber {
                await whisperTranscriber.cancel()
            }
        }
        liveStopTask = task
        return task
    }

    private func showBusyState() {
        state = .busy
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.activeSession == nil, self.state == .busy else { return }
            self.state = .idle
        }
    }

    private func startDurationTimer() {
        guard durationTimer == nil, let session = activeSession else { return }
        durationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            let now = Date()
            Task { @MainActor in
                guard let self, self.activeSession?.id == session.id else { return }
                self.recordingDuration = now.timeIntervalSince(session.startedAt)
            }
        }
        RunLoop.main.add(durationTimer!, forMode: .common)
    }

    private func stopDurationTimer() {
        durationTimer?.invalidate()
        durationTimer = nil
    }

    private func startBlinking() {
        guard blinkTimer == nil else { return }
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.isBlinking.toggle()
            }
        }
        RunLoop.main.add(blinkTimer!, forMode: .common)
    }

    private func stopBlinking() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        isBlinking = false
    }
}
