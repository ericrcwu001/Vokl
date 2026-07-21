import AVFoundation
import FluidAudio
import Foundation

actor FluidAudioLiveTranscriber {
    private var manager: (any StreamingAsrManager)?
    private var pendingBuffers: [AVAudioPCMBuffer] = []
    private var pendingDuration: TimeInterval = 0
    private var isReady = false
    private var isCancelled = false
    private let maximumPendingDuration: TimeInterval = 30

    func start(onPartial: @escaping @Sendable (String) -> Void) async throws {
        isCancelled = false
        let manager = StreamingModelVariant.parakeetEou320ms.createManager()
        self.manager = manager
        await manager.setPartialTranscriptCallback(onPartial)
        try await manager.loadModels()
        try Task.checkCancellation()
        guard !isCancelled else { throw CancellationError() }

        isReady = true
        let bufferedAudio = pendingBuffers
        pendingBuffers.removeAll(keepingCapacity: false)
        pendingDuration = 0

        for buffer in bufferedAudio {
            try Task.checkCancellation()
            guard !isCancelled else { throw CancellationError() }
            try await manager.appendAudio(buffer)
            try await manager.processBufferedAudio()
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) async {
        guard !isCancelled else { return }
        guard isReady, let manager else {
            enqueue(buffer)
            return
        }

        do {
            try await manager.appendAudio(buffer)
            try await manager.processBufferedAudio()
        } catch is CancellationError {
            return
        } catch {
            // Live preview is best-effort. The durable recording remains the
            // authoritative source for final batch transcription.
            isReady = false
        }
    }

    func cancel() async {
        isCancelled = true
        isReady = false
        pendingBuffers.removeAll(keepingCapacity: false)
        pendingDuration = 0
        if let manager {
            await manager.cleanup()
        }
        self.manager = nil
    }

    private func enqueue(_ buffer: AVAudioPCMBuffer) {
        pendingBuffers.append(buffer)
        pendingDuration += Double(buffer.frameLength) / buffer.format.sampleRate

        while pendingDuration > maximumPendingDuration, !pendingBuffers.isEmpty {
            let removed = pendingBuffers.removeFirst()
            pendingDuration -= Double(removed.frameLength) / removed.format.sampleRate
        }
    }
}
