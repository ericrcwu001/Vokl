import Foundation
import AVFoundation
import Combine

enum RecordingRegenerationError: LocalizedError, Equatable, Sendable {
    case audioFileNotFound(recordingID: UUID)
    case preparationFailed(recordingID: UUID)

    var errorDescription: String? {
        switch self {
        case .audioFileNotFound:
            return "The original audio file could not be found. The existing transcript was not changed."
        case .preparationFailed:
            return "The recording could not be prepared for regeneration. The existing transcript was not changed. Please try again."
        }
    }
}

/// Keeps the same recording ID from being revived while either producer that
/// can still write its previous attempt is active. Centralizing this ordering
/// makes the cross-orchestrator contract testable without exposing either
/// orchestrator's internal task state.
@MainActor
enum RecordingRegenerationDrainGate {
    static func waitThenPrepare<Prepared>(
        waitForQueueProducer: () async -> Void,
        waitForLiveDictationProducer: () async -> Void,
        prepare: () async throws -> Prepared
    ) async throws -> Prepared {
        try Task.checkCancellation()
        await waitForQueueProducer()
        try Task.checkCancellation()
        await waitForLiveDictationProducer()
        try Task.checkCancellation()
        return try await prepare()
    }
}

@MainActor
struct RecordingRegenerationPreparer {
    @discardableResult
    static func prepare(
        recording: Recording,
        settingsSnapshot: TranscriptionSettingsSnapshot,
        resolvedSourceURL: URL?,
        persistence: any RecordingRegenerationPersisting
    ) async throws -> URL {
        guard let resolvedSourceURL else {
            throw RecordingRegenerationError.audioFileNotFound(
                recordingID: recording.id
            )
        }

        do {
            try await persistence.prepareRecordingForRegeneration(
                recording.id,
                expectedRevision: recording.revision,
                settingsSnapshot: settingsSnapshot,
                sourceURL: resolvedSourceURL.path
            )
        } catch {
            throw RecordingRegenerationError.preparationFailed(
                recordingID: recording.id
            )
        }
        return resolvedSourceURL
    }
}

@MainActor
class TranscriptionQueue: ObservableObject {
    static let shared = TranscriptionQueue()

    @Published private(set) var isProcessing = false
    @Published private(set) var currentRecordingId: UUID?

    private let transcriptionService: TranscriptionService
    private let recordingStore: RecordingStore
    private var processingTask: Task<Void, Never>?
    private var currentTranscriptionTask: Task<Void, Never>?
    private var cancelledRecordingIds: Set<UUID> = []
    private var recordingDrainWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var progressWriteTask: Task<Void, Never>?
    private var progressWriteSequence: UInt64 = 0
    private var progressCancellable: AnyCancellable?

    private init() {
        self.transcriptionService = TranscriptionService.shared
        self.recordingStore = RecordingStore.shared
        setupProgressObserver()
    }
    
    private func setupProgressObserver() {
        progressCancellable = transcriptionService.$progress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newProgress in
                guard let self = self,
                      let recordingId = self.currentRecordingId,
                      newProgress > 0,
                      newProgress < 1.0 else { return }
                
                let precedingWrite = self.progressWriteTask
                self.progressWriteSequence &+= 1
                self.progressWriteTask = Task { @MainActor [weak self] in
                    await precedingWrite?.value
                    guard let self,
                          self.currentRecordingId == recordingId else { return }
                    _ = await self.recordingStore.updateRecordingStatusOnly(
                        recordingId,
                        progress: newProgress,
                        status: .transcribing
                    )
                }
            }
    }

    /// Durably cancels a queued/in-flight recording. Callers can await this to
    /// guarantee the absorbing state committed before publishing terminal UI.
    @discardableResult
    func cancelRecording(
        _ recordingId: UUID
    ) async throws -> DurableRecordingCancellationResult {
        cancelledRecordingIds.insert(recordingId)
        let isCurrent = currentRecordingId == recordingId

        if isCurrent {
            transcriptionService.cancelTranscription()
            currentTranscriptionTask?.cancel()
        }

        let result = try await recordingStore.cancelRecordingDurably(recordingId)
        // A queued item is now excluded from the pending query. Keep the
        // marker only while an in-flight task still needs to observe it.
        if !isCurrent {
            clearCancellation(recordingId)
        }
        return result
    }

    /// User-facing delete semantics: cancel first, await the commit, then
    /// physically delete. RecordingStore deliberately has no queue dependency.
    func cancelAndDeleteRecording(_ recording: Recording) async throws {
        if recording.isPending || currentRecordingId == recording.id {
            _ = try await cancelRecording(recording.id)
            await waitForRecordingDrain(recording.id)
        }
        try await recordingStore.deleteRecordingPermanently(recording)
    }

    func cancelAndDeleteAllRecordings() async throws {
        let recordings = try await recordingStore.fetchAllRecordings()
        for recording in recordings where recording.isPending
            || currentRecordingId == recording.id {
            _ = try await cancelRecording(recording.id)
            await waitForRecordingDrain(recording.id)
        }
        try await recordingStore.deleteAllRecordingsPermanently()
    }

    private func isRecordingCancelled(_ recordingId: UUID) -> Bool {
        return cancelledRecordingIds.contains(recordingId)
    }

    private func clearCancellation(_ recordingId: UUID) {
        cancelledRecordingIds.remove(recordingId)
    }

    private func waitForRecordingDrain(_ recordingID: UUID) async {
        guard currentRecordingId == recordingID else { return }
        await withCheckedContinuation { continuation in
            recordingDrainWaiters[recordingID, default: []].append(continuation)
        }
    }

    private func publishRecordingDrained(_ recordingID: UUID) {
        let waiters = recordingDrainWaiters.removeValue(forKey: recordingID) ?? []
        waiters.forEach { $0.resume() }
    }

    /// Combine delivers progress synchronously but persistence is asynchronous.
    /// Drain every write scheduled for this attempt before the recording ID can
    /// be reused, including writes appended while an earlier write was waiting.
    private func drainProgressWrites(for recordingID: UUID) async {
        while currentRecordingId == recordingID {
            let targetSequence = progressWriteSequence
            await progressWriteTask?.value
            guard progressWriteSequence == targetSequence else { continue }
            progressWriteTask = nil
            return
        }
    }

    func startProcessingQueue() {
        guard !isProcessing else { return }

        isProcessing = true

        processingTask = Task {
            await cleanupMissingFiles()
            await processQueue()
            isProcessing = false
            processingTask = nil
        }
    }

    private func cleanupMissingFiles() async {
        let pendingRecordings = recordingStore.getPendingRecordings()

        let recordingsToDelete = await Task.detached(priority: .utility) {
            var toDelete: [Recording] = []
            for recording in pendingRecordings {
                guard let sourceURLString = recording.sourceFileURL,
                      !sourceURLString.isEmpty else {
                    toDelete.append(recording)
                    continue
                }

                let sourceURL = URL(fileURLWithPath: sourceURLString)
                if !FileManager.default.fileExists(atPath: sourceURL.path) {
                    toDelete.append(recording)
                }
            }
            return toDelete
        }.value
        
        for recording in recordingsToDelete {
            try? await recordingStore.deleteRecordingPermanently(recording)
        }
    }

    func addFileToQueue(url: URL) async {
        do {
            let durationInSeconds = await (try? Task.detached(priority: .userInitiated) {
                let asset = AVAsset(url: url)
                let duration = try await asset.load(.duration)
                return CMTimeGetSeconds(duration)
            }.value) ?? 0.0

            let id = UUID()
            let timestamp = Date()
            let fileName = Recording.fileName(for: id)
            let settings = Settings()

            let recording = Recording(
                id: id,
                timestamp: timestamp,
                fileName: fileName,
                transcription: "",
                duration: durationInSeconds,
                status: .pending,
                progress: 0.0,
                sourceFileURL: url.path,
                transcriptionPurpose: TranscriptionPurpose.fileImport.persistedValue,
                settingsSnapshot: try? JSONEncoder().encode(
                    TranscriptionSettingsSnapshot(settings: settings)
                )
            )

            try await recordingStore.addRecordingSync(recording)

            startProcessingQueue()
        } catch {
            print("Failed to add file to queue: \(error)")
        }
    }

    func requeueRecording(
        _ recording: Recording,
        settingsPolicy: RegenerationSettingsPolicy = .original
    ) async throws {
        // Capture the explicit choice at invocation time, before any file I/O
        // or queue work can observe later preference changes.
        let settingsSnapshot = recording.settingsSnapshotForRegeneration(
            policy: settingsPolicy,
            currentSettings: Settings()
        )
        // A canceled/completed row may become visible just before the old
        // in-flight task has stopped writing. Do not revive the same recording
        // ID until that attempt has fully drained and its cancellation marker
        // has been cleared.
        _ = try await RecordingRegenerationDrainGate.waitThenPrepare(
            waitForQueueProducer: {
                await self.waitForRecordingDrain(recording.id)
            },
            waitForLiveDictationProducer: {
                await RecordingCoordinator.shared.waitForSessionDrain(recording.id)
            },
            prepare: {
                let sourceURL: URL? = await Task.detached(
                    priority: .userInitiated
                ) {
                    if let existingSource = recording.sourceFileURL,
                       !existingSource.isEmpty,
                       FileManager.default.fileExists(atPath: existingSource) {
                        return URL(fileURLWithPath: existingSource)
                    } else if FileManager.default.fileExists(
                        atPath: recording.url.path
                    ) {
                        return recording.url
                    }
                    return nil
                }.value
                try await RecordingRegenerationPreparer.prepare(
                    recording: recording,
                    settingsSnapshot: settingsSnapshot,
                    resolvedSourceURL: sourceURL,
                    persistence: self.recordingStore
                )
            }
        )

        startProcessingQueue()
    }

    private func processQueue() async {
        while !Task.isCancelled,
              let recording = recordingStore.getNextPendingRecording() {
            currentRecordingId = recording.id
            await processRecording(recording)
            await drainProgressWrites(for: recording.id)
            currentRecordingId = nil
            publishRecordingDrained(recording.id)
        }
    }

    private func processRecording(_ recording: Recording) async {
        if isRecordingCancelled(recording.id) {
            if await persistQueuedCancellation(recording.id) {
                clearCancellation(recording.id)
            } else {
                processingTask?.cancel()
            }
            return
        }

        guard let sourceURLString = recording.sourceFileURL,
              !sourceURLString.isEmpty else {
            await recordingStore.updateRecordingProgressOnlySync(
                recording.id,
                transcription: "Source file not found",
                progress: 0.0,
                status: .failed
            )
            return
        }

        let sourceURL = URL(fileURLWithPath: sourceURLString)

        let sourceExists = await Task.detached(priority: .userInitiated) {
            FileManager.default.fileExists(atPath: sourceURL.path)
        }.value
        
        guard sourceExists else {
            await recordingStore.updateRecordingProgressOnlySync(
                recording.id,
                transcription: "Source file not found",
                progress: 0.0,
                status: .failed
            )
            return
        }

        let isRegeneration = !recording.transcription.isEmpty && 
            recording.transcription != "In queue..." && 
            recording.transcription != "Starting transcription..."

        if isRegeneration {
            await recordingStore.updateRecordingStatusOnly(
                recording.id,
                progress: 0.0,
                status: .converting
            )
        } else {
            await recordingStore.updateRecordingProgressOnlySync(
                recording.id,
                transcription: "",
                progress: 0.0,
                status: .converting
            )
        }

        currentTranscriptionTask = Task {
            do {
                if isRecordingCancelled(recording.id) {
                    return
                }

                if isRecordingCancelled(recording.id) || Task.isCancelled {
                    return
                }

                let settings = recording.settingsForTranscription(
                    currentSettings: Settings()
                )
                let outcome = try await transcriptionService.transcribeAudio(
                    url: sourceURL,
                    settings: settings,
                    purpose: recording.originalPurpose
                )
                let text: String
                let processedTranscription: ProcessedTranscription?
                switch outcome {
                case .transcript(let transcript):
                    text = transcript.finalText
                    processedTranscription = transcript
                case .noSpeech:
                    text = ""
                    processedTranscription = nil
                }

                if isRecordingCancelled(recording.id) || Task.isCancelled {
                    return
                }

                let finalURL = recording.url
                try await Task.detached(priority: .userInitiated) {
                    try? FileManager.default.createDirectory(
                        at: Recording.recordingsDirectory,
                        withIntermediateDirectories: true
                    )

                    if sourceURL.path != finalURL.path {
                        try FileManager.default.copyItem(at: sourceURL, to: finalURL)
                    }
                }.value

                await recordingStore.updateRecordingProgressOnlySync(
                    recording.id,
                    transcription: text,
                    progress: 1.0,
                    status: .completed,
                    isRegeneration: false,
                    processedTranscription: processedTranscription
                )

            } catch {
                if !isRecordingCancelled(recording.id) && !Task.isCancelled {
                    await recordingStore.updateRecordingProgressOnlySync(
                        recording.id,
                        transcription: "Failed to transcribe: \(error.localizedDescription)",
                        progress: 0.0,
                        status: .failed,
                        isRegeneration: false
                    )
                }
            }
        }

        await currentTranscriptionTask?.value
        currentTranscriptionTask = nil
        if isRecordingCancelled(recording.id) {
            guard await persistQueuedCancellation(recording.id) else {
                processingTask?.cancel()
                return
            }
        }
        clearCancellation(recording.id)
    }

    private func persistQueuedCancellation(_ recordingID: UUID) async -> Bool {
        do {
            _ = try await recordingStore.cancelRecordingDurably(recordingID)
            return true
        } catch {
            print("Failed to persist recording cancellation: \(error)")
            return false
        }
    }

}
