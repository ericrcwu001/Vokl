import AVFoundation
import FluidAudio
import Foundation

/// Best-effort rolling-window transcription for recording feedback. It keeps
/// model inference serialized, coalesces microphone buffers while a decode is
/// running, and never replaces the final full-file transcription.
actor WhisperLiveTranscriber {
    struct Configuration {
        let minimumSampleCount: Int
        let cadenceSampleCount: Int
        let windowSampleCount: Int
        let overlapSampleCount: Int

        static let standard = Configuration(
            minimumSampleCount: 16_000,
            cadenceSampleCount: 14_400,
            windowSampleCount: 192_000,
            overlapSampleCount: 64_000
        )

        init(
            minimumSampleCount: Int,
            cadenceSampleCount: Int,
            windowSampleCount: Int,
            overlapSampleCount: Int
        ) {
            precondition(minimumSampleCount > 0)
            precondition(cadenceSampleCount > 0)
            precondition(windowSampleCount >= minimumSampleCount)
            precondition(overlapSampleCount >= 0 && overlapSampleCount < windowSampleCount)
            self.minimumSampleCount = minimumSampleCount
            self.cadenceSampleCount = cadenceSampleCount
            self.windowSampleCount = windowSampleCount
            self.overlapSampleCount = overlapSampleCount
        }
    }

    typealias Inference = @Sendable ([Float]) async throws -> String
    typealias CancelInference = @Sendable () async -> Void
    typealias PartialHandler = @Sendable (String) -> Void

    private let configuration: Configuration
    private let audioConverter = AudioConverter()
    private let inference: Inference
    private let cancelInference: CancelInference
    private let onPartial: PartialHandler

    private var samples: [Float] = []
    private var samplesSinceLastInference = 0
    private var transcript = WhisperLiveTranscriptMerger()
    private var inferenceTask: Task<Void, Never>?
    private var windowRevision = 0
    private var sessionGeneration = 0
    private var isCancelled = false

    init(
        configuration: Configuration = .standard,
        inference: @escaping Inference,
        cancelInference: @escaping CancelInference,
        onPartial: @escaping PartialHandler
    ) {
        self.configuration = configuration
        self.inference = inference
        self.cancelInference = cancelInference
        self.onPartial = onPartial
        samples.reserveCapacity(configuration.windowSampleCount)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard !isCancelled else { return }
        do {
            appendSamples(try audioConverter.resampleBuffer(buffer))
        } catch {
            // Partial transcription is optional. The recorder still writes the
            // original buffer to the durable audio file.
        }
    }

    /// Internal sample entry point keeps cadence/window behavior deterministic
    /// and independently testable from AVAudioConverter.
    func appendSamples(_ newSamples: [Float]) {
        guard !isCancelled, !newSamples.isEmpty else { return }
        samples.append(contentsOf: newSamples)
        samplesSinceLastInference += newSamples.count

        let stepSampleCount = configuration.windowSampleCount - configuration.overlapSampleCount
        while samples.count > configuration.windowSampleCount {
            transcript.advanceWindow()
            samples.removeFirst(min(stepSampleCount, samples.count))
            windowRevision &+= 1
            // Decode the retained overlap promptly rather than waiting for a
            // completely new cadence interval.
            samplesSinceLastInference = max(
                samplesSinceLastInference,
                configuration.cadenceSampleCount
            )
        }

        scheduleInferenceIfNeeded()
    }

    func cancel() async {
        guard !isCancelled else { return }
        isCancelled = true
        sessionGeneration &+= 1

        let pendingInference = inferenceTask
        pendingInference?.cancel()
        if pendingInference != nil {
            await cancelInference()
            await pendingInference?.value
        }

        inferenceTask = nil
        samples.removeAll(keepingCapacity: false)
        samplesSinceLastInference = 0
        transcript.reset()
    }

    private func scheduleInferenceIfNeeded() {
        guard !isCancelled,
              inferenceTask == nil,
              samples.count >= configuration.minimumSampleCount,
              samplesSinceLastInference >= configuration.cadenceSampleCount else { return }

        let snapshot = samples
        let revision = windowRevision
        let generation = sessionGeneration
        let inference = inference
        samplesSinceLastInference = 0

        inferenceTask = Task {
            do {
                let text = try await inference(snapshot)
                try Task.checkCancellation()
                inferenceCompleted(
                    .success(text),
                    revision: revision,
                    generation: generation
                )
            } catch {
                inferenceCompleted(
                    .failure(error),
                    revision: revision,
                    generation: generation
                )
            }
        }
    }

    private func inferenceCompleted(
        _ result: Result<String, Error>,
        revision: Int,
        generation: Int
    ) {
        inferenceTask = nil
        guard !isCancelled, generation == sessionGeneration else { return }

        if revision == windowRevision, case .success(let text) = result {
            let partial = transcript.updateCurrentWindow(text)
            if !partial.isEmpty {
                onPartial(partial)
            }
        }

        // Microphone buffers received during inference are intentionally
        // coalesced into one new snapshot.
        scheduleInferenceIfNeeded()
    }
}

struct WhisperLiveTranscriptMerger {
    private var committedText = ""
    private var currentWindowText = ""
    private var stabilizer = WhisperPartialTranscriptStabilizer()

    mutating func updateCurrentWindow(_ text: String) -> String {
        currentWindowText = stabilizer.update(text)
        return Self.mergeOverlapping(committedText, currentWindowText)
    }

    mutating func advanceWindow() {
        committedText = Self.mergeOverlapping(committedText, currentWindowText)
        currentWindowText = ""
        stabilizer.reset()
    }

    mutating func reset() {
        committedText = ""
        currentWindowText = ""
        stabilizer.reset()
    }

    static func mergeOverlapping(_ earlier: String, _ later: String) -> String {
        let earlierWords = words(in: earlier)
        let laterWords = words(in: later)
        guard !earlierWords.isEmpty else { return laterWords.joined(separator: " ") }
        guard !laterWords.isEmpty else { return earlierWords.joined(separator: " ") }

        let maximumOverlap = min(earlierWords.count, laterWords.count)
        var overlap = 0
        if maximumOverlap > 0 {
            for count in stride(from: maximumOverlap, through: 1, by: -1) {
                let earlierStart = earlierWords.count - count
                let matches = (0..<count).allSatisfy { offset in
                    normalized(earlierWords[earlierStart + offset]) == normalized(laterWords[offset])
                }
                if matches {
                    overlap = count
                    break
                }
            }
        }

        return (earlierWords + laterWords.dropFirst(overlap)).joined(separator: " ")
    }

    fileprivate static func words(in text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    fileprivate static func normalized(_ word: String) -> String {
        let normalizedScalars = word.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }
        let normalized = normalizedScalars.map(String.init).joined()
        return normalized.isEmpty ? word.lowercased() : normalized
    }
}

struct WhisperPartialTranscriptStabilizer {
    private var previousWords: [String] = []

    mutating func update(_ text: String) -> String {
        let incomingWords = WhisperLiveTranscriptMerger.words(in: text)
        guard !incomingWords.isEmpty else {
            return previousWords.joined(separator: " ")
        }

        let commonCount = zip(previousWords, incomingWords).prefix { previous, incoming in
            WhisperLiveTranscriptMerger.normalized(previous)
                == WhisperLiveTranscriptMerger.normalized(incoming)
        }.count

        // Preserve the spelling and punctuation of words Whisper agreed on in
        // consecutive passes, while allowing its unstable tail to be revised.
        previousWords = Array(previousWords.prefix(commonCount))
            + incomingWords.dropFirst(commonCount)
        return previousWords.joined(separator: " ")
    }

    mutating func reset() {
        previousWords.removeAll(keepingCapacity: false)
    }
}
