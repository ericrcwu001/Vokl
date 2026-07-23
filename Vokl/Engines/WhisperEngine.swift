import Foundation
import AVFoundation
import CoreAudioTypes

private final class ProgressContext: @unchecked Sendable {
    let onProgress: ((Float) -> Void)?
    private var _lastReportedProgress: Float = 0.0
    private let lock = NSLock()

    init(onProgress: ((Float) -> Void)?) {
        self.onProgress = onProgress
    }
    
    var lastReportedProgress: Float {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _lastReportedProgress
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _lastReportedProgress = newValue
        }
    }
}

private final class AudioConverterInputState: @unchecked Sendable {
    private let lock = NSLock()
    private var hasProvidedBuffer = false

    func claimBuffer() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !hasProvidedBuffer else { return false }
        hasProvidedBuffer = true
        return true
    }
}

class WhisperEngine: TranscriptionEngine {
    var engineName: String { "Whisper" }

    private let configuredModelPath: String?
    
    private var context: MyWhisperContext?
    private let inferenceLock = NSLock()
    private let stateLock = NSLock()
    private var _isCancelled = false
    private var _abortFlag: UnsafeMutablePointer<Bool>?
    private var progressContext: ProgressContext?
    
    var onProgressUpdate: ((Float) -> Void)?
    
    var isModelLoaded: Bool {
        context != nil
    }

    init(modelPath: String? = nil) {
        self.configuredModelPath = modelPath
    }
    
    func initialize() async throws {
        let modelPath = configuredModelPath
            ?? AppPreferences.shared.selectedWhisperModelPath
            ?? AppPreferences.shared.selectedModelPath
        guard let modelPath = modelPath else {
            throw TranscriptionError.contextInitializationFailed
        }
        
        let params = WhisperContextParams()
        context = MyWhisperContext.initFromFileNoState(path: modelPath, params: params)
        
        guard context != nil else {
            throw TranscriptionError.contextInitializationFailed
        }
    }
    
    func transcribeAudio(url: URL, settings: Settings) async throws -> EngineTranscript {
        // Notify conversion start (0-10% is conversion phase)
        onProgressUpdate?(0.05)
        
        guard let samples = try await convertAudioToPCM(fileURL: url) else {
            throw TranscriptionError.audioConversionFailed
        }
        
        // Conversion done, now processing
        onProgressUpdate?(0.10)
        
        try Task.checkCancellation()

        return try runInference(samples: samples, settings: settings, isPreview: false)
    }

    /// Runs a lightweight rolling-window decode using the model already loaded
    /// for the final transcription. The final full-file decode remains the
    /// source of truth; this text is only immediate recording feedback.
    func transcribePreview(samples: [Float], settings: Settings) async throws -> String {
        try Task.checkCancellation()
        let transcript = try runInference(samples: samples, settings: settings, isPreview: true)
        try Task.checkCancellation()
        return transcript.text
    }

    private func runInference(
        samples: [Float],
        settings: Settings,
        isPreview: Bool
    ) throws -> EngineTranscript {
        guard !samples.isEmpty else {
            return EngineTranscript(
                text: "",
                detectedSpeech: false,
                outputLanguageCode: nil,
                localeProvenance: .unknown
            )
        }

        // MyWhisperContext owns a single mutable inference state. Preview and
        // final decoding must never touch it concurrently.
        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        try Task.checkCancellation()
        guard let context else {
            throw TranscriptionError.contextInitializationFailed
        }
        guard context.initState() else {
            throw TranscriptionError.contextInitializationFailed
        }
        defer {
            // Keep model weights resident, but release per-decode buffers.
            context.freeState()
        }

        let abortFlag = beginInference()
        let progressContext = isPreview ? nil : ProgressContext(onProgress: onProgressUpdate)
        self.progressContext = progressContext
        defer {
            endInference(abortFlag)
            self.progressContext = nil
        }

        let nThreads = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 8))
        
        var params = WhisperFullParams()
        params.strategy = !isPreview && settings.useBeamSearch ? .beamSearch : .greedy
        params.nThreads = Int32(nThreads)
        params.noTimestamps = isPreview || !settings.showTimestamps
        params.suppressBlank = settings.suppressBlankAudio
        params.translate = settings.translateToEnglish
        let isAutoDetect = settings.selectedLanguage == "auto"
        params.language = isAutoDetect ? nil : settings.selectedLanguage
        params.detectLanguage = false // means that it only detects the language and does not process the transcription
        params.temperature = Float(settings.temperature)
        params.noSpeechThold = Float(settings.noSpeechThreshold)
        params.initialPrompt = settings.initialPrompt.isEmpty ? nil : settings.initialPrompt
        
        typealias GGMLAbortCallback = @convention(c) (UnsafeMutableRawPointer?) -> Bool
        let abortCallback: GGMLAbortCallback = { userData in
            guard let userData = userData else { return false }
            let flag = userData.assumingMemoryBound(to: Bool.self)
            return flag.pointee
        }
        
        // Progress callback: whisper reports 0-100%, we map to 10-95%
        // Note: callback is called from C code, we need to bridge to Swift safely
        typealias WhisperProgressCallback = @convention(c) (OpaquePointer?, OpaquePointer?, Int32, UnsafeMutableRawPointer?) -> Void
        let progressCallback: WhisperProgressCallback = { _, _, progressPercent, userData in
            guard let userData = userData else { return }
            let ctx = Unmanaged<ProgressContext>.fromOpaque(userData).takeUnretainedValue()
            // Map whisper progress (0-100) to our range (10-95%)
            let normalizedProgress = 0.10 + (Float(progressPercent) / 100.0) * 0.85
            // Report every progress update for smooth animation
            if normalizedProgress > ctx.lastReportedProgress {
                ctx.lastReportedProgress = normalizedProgress
                DispatchQueue.main.async {
                    ctx.onProgress?(normalizedProgress)
                }
            }
        }
        
        if let progressContext {
            params.progressCallback = progressCallback
            params.progressCallbackUserData = Unmanaged.passUnretained(progressContext).toOpaque()
        }
        
        if !isPreview && settings.useBeamSearch {
            params.beamSearchBeamSize = Int32(settings.beamSize)
        }
        
        params.printRealtime = false
        params.print_realtime = false
        
        var cParams = params.toC()
        cParams.abort_callback = abortCallback
        
        cParams.abort_callback_user_data = UnsafeMutableRawPointer(abortFlag)
        
        try Task.checkCancellation()
        
        guard context.full(samples: samples, params: &cParams) else {
            if cancellationWasRequested() || Task.isCancelled {
                throw CancellationError()
            }
            throw TranscriptionError.processingFailed
        }
        
        try Task.checkCancellation()
        
        var text = ""
        let nSegments = context.fullNSegments
        
        for i in 0..<nSegments {
            if i % 5 == 0 {
                try Task.checkCancellation()
            }
            
            guard let segmentText = context.fullGetSegmentText(iSegment: i) else { continue }
            
            if !isPreview && settings.showTimestamps {
                let t0 = context.fullGetSegmentT0(iSegment: i)
                let t1 = context.fullGetSegmentT1(iSegment: i)
                text += String(format: "[%.1f->%.1f] ", Float(t0) / 100.0, Float(t1) / 100.0)
            }
            text += segmentText + "\n"
        }
        
        let cleanedText = text
            .replacingOccurrences(of: "[MUSIC]", with: "")
            .replacingOccurrences(of: "[BLANK_AUDIO]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        var processedText = cleanedText
        if settings.shouldApplyAsianAutocorrect && !cleanedText.isEmpty {
            processedText = AutocorrectWrapper.format(cleanedText)
        }
        
        let outputLanguageCode: String?
        let localeProvenance: TranscriptLocaleProvenance
        if settings.translateToEnglish {
            outputLanguageCode = "en"
            localeProvenance = .translated
        } else if settings.selectedLanguage != "auto" {
            outputLanguageCode = settings.selectedLanguage
            localeProvenance = .explicit
        } else if context.fullLangId >= 0,
                  let detected = MyWhisperContext.langStr(id: context.fullLangId) {
            outputLanguageCode = detected
            localeProvenance = .engineKnown
        } else {
            outputLanguageCode = nil
            localeProvenance = .unknown
        }

        return EngineTranscript(
            text: processedText,
            detectedSpeech: !processedText.isEmpty,
            outputLanguageCode: outputLanguageCode,
            localeProvenance: localeProvenance
        )
    }
    
    func cancelTranscription() {
        stateLock.lock()
        _isCancelled = true
        _abortFlag?.pointee = true
        stateLock.unlock()
    }

    func releaseResources() async {
        cancelTranscription()
        clearContext()
    }

    private func clearContext() {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        context = nil
        progressContext = nil
    }
    
    func getSupportedLanguages() -> [String] {
        return LanguageUtil.availableLanguages
    }

    private func beginInference() -> UnsafeMutablePointer<Bool> {
        stateLock.lock()
        defer { stateLock.unlock() }

        if let oldFlag = _abortFlag {
            oldFlag.deinitialize(count: 1)
            oldFlag.deallocate()
        }

        let flag = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        flag.initialize(to: false)
        _abortFlag = flag
        _isCancelled = false
        return flag
    }

    private func endInference(_ flag: UnsafeMutablePointer<Bool>) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _abortFlag == flag else { return }
        flag.deinitialize(count: 1)
        flag.deallocate()
        _abortFlag = nil
    }

    private func cancellationWasRequested() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isCancelled
    }
    
    private nonisolated func resolveFileURL(_ fileURL: URL) throws -> (URL, Bool) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 12) ?? Data()
        guard data.count >= 12 else { return (fileURL, false) }

        let ext = fileURL.pathExtension.lowercased()

        let isMP4Header = data[4...7].elementsEqual([0x66, 0x74, 0x79, 0x70]) // "ftyp"
        if isMP4Header && ext != "m4a" && ext != "mp4" && ext != "m4b" && ext != "aac" {
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("m4a")
            try FileManager.default.copyItem(at: fileURL, to: tmpURL)
            return (tmpURL, true)
        }

        return (fileURL, false)
    }

    nonisolated func convertAudioToPCM(fileURL: URL) async throws -> [Float]? {
        return try await Task.detached(priority: .userInitiated) {
            let (resolvedURL, isTempFile) = try self.resolveFileURL(fileURL)
            defer {
                if isTempFile { try? FileManager.default.removeItem(at: resolvedURL) }
            }
            let audioFile = try AVAudioFile(forReading: resolvedURL)
            let sourceFormat = audioFile.processingFormat
            let totalFrames = audioFile.length
            
            guard let targetFormat = self.makeTargetFormat(channelCount: sourceFormat.channelCount) else {
                return nil
            }
            
            let sourceRate = sourceFormat.sampleRate
            let targetRate = targetFormat.sampleRate
            let ratio = targetRate / sourceRate

            // Whisper requires one contiguous PCM array for inference. A
            // sequential conversion avoids retaining that final array plus one
            // full segment array per CPU core.
            return try self.convertSequential(
                fileURL: resolvedURL,
                sourceFormat: sourceFormat,
                targetFormat: targetFormat,
                ratio: ratio,
                totalFrames: totalFrames
            )
        }.value
    }
    
    private nonisolated func convertSequential(
        fileURL: URL,
        sourceFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        ratio: Double,
        totalFrames: AVAudioFramePosition
    ) throws -> [Float]? {
        let audioFile = try AVAudioFile(forReading: fileURL)
        
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return nil
        }
        converter.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
        
        let outputFrameCount = AVAudioFrameCount(Double(totalFrames) * ratio) + 1024
        // Reuse modest buffers while the final PCM array grows. The previous
        // one-million-frame buffers could add several megabytes per channel.
        let inputChunkSize: AVAudioFrameCount = 131072
        
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputChunkSize) else {
            return nil
        }
        
        var result = [Float]()
        result.reserveCapacity(Int(outputFrameCount))
        
        let outputChunkSize = AVAudioFrameCount(Double(inputChunkSize) * ratio) + 256
        guard let chunkOutputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputChunkSize) else {
            return nil
        }
        
        while audioFile.framePosition < totalFrames {
            inputBuffer.frameLength = 0
            try audioFile.read(into: inputBuffer, frameCount: inputChunkSize)
            
            if inputBuffer.frameLength == 0 { break }
            
            let inputState = AudioConverterInputState()
            var error: NSError?
            
            let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
                guard inputState.claimBuffer() else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                outStatus.pointee = .haveData
                return inputBuffer
            }
            
            chunkOutputBuffer.frameLength = 0
            converter.convert(to: chunkOutputBuffer, error: &error, withInputFrom: inputBlock)
            
            if let error = error {
                print("Conversion error: \(error)")
                break
            }
            
            appendMixedSamples(from: chunkOutputBuffer, to: &result)
        }
        
        return result.isEmpty ? nil : result
    }
    
    private nonisolated func appendMixedSamples(from buffer: AVAudioPCMBuffer, to output: inout [Float]) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData else { return }
        
        let channelCount = Int(buffer.format.channelCount)
        if channelCount == 1 {
            let mono = UnsafeBufferPointer(start: channelData[0], count: frameCount)
            output.append(contentsOf: mono)
            return
        }
        
        let activityThreshold: Float = 0.0001
        var activeChannels: [Int] = []
        activeChannels.reserveCapacity(channelCount)
        
        for channel in 0..<channelCount {
            let channelSamples = UnsafeBufferPointer(start: channelData[channel], count: frameCount)
            var energy: Float = 0
            for sample in channelSamples {
                energy += sample * sample
            }
            let rms = sqrtf(energy / Float(frameCount))
            if rms > activityThreshold {
                activeChannels.append(channel)
            }
        }
        
        if activeChannels.isEmpty {
            activeChannels = Array(0..<channelCount)
        }
        
        let normalization = 1.0 / Float(activeChannels.count)
        output.reserveCapacity(output.count + frameCount)
        
        for frame in 0..<frameCount {
            var mixed: Float = 0
            for channel in activeChannels {
                mixed += channelData[channel][frame]
            }
            output.append(mixed * normalization)
        }
    }
    
    nonisolated func makeTargetFormat(channelCount: AVAudioChannelCount) -> AVAudioFormat? {
        guard channelCount > 0 else { return nil }
        
        let layoutTag = AudioChannelLayoutTag(kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channelCount))
        guard let channelLayout = AVAudioChannelLayout(layoutTag: layoutTag) else { return nil }
        
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            interleaved: false,
            channelLayout: channelLayout
        )
    }
}
