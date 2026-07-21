import AVFoundation
import Foundation
import SwiftUI
import AppKit
import CoreAudio

class AudioRecorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var isPlaying = false
    @Published var currentlyPlayingURL: URL?
    @Published var canRecord = false
    @Published var isConnecting = false

    private var audioEngine: AVAudioEngine?
    private var audioFile: AVAudioFile?
    private var audioPlayer: AVAudioPlayer?
    private var notificationSound: NSSound?
    private let temporaryDirectory: URL
    private var currentRecordingURL: URL?
    private var notificationObserver: Any?
    private var microphoneChangeObserver: Any?
    private var connectionCheckTimer: DispatchSourceTimer?
    private var recordingDeviceID: AudioDeviceID?
    private let inputLevelLock = NSLock()
    private var inputLevel = 0.0
    private let audioBufferHandlerLock = NSLock()
    private var audioBufferHandler: ((AVAudioPCMBuffer) -> Void)?

    // MARK: - Singleton Instance

    static let shared = AudioRecorder()

    override private init() {
        let tempDir = FileManager.default.temporaryDirectory
        temporaryDirectory = tempDir.appendingPathComponent("temp_recordings")

        super.init()
        createTemporaryDirectoryIfNeeded()
        setup()
    }

    deinit {
        if let observer = notificationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = microphoneChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func setup() {
        updateCanRecordStatus()

        notificationObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasConnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateCanRecordStatus()
        }

        NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateCanRecordStatus()
        }

        microphoneChangeObserver = NotificationCenter.default.addObserver(
            forName: .microphoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateCanRecordStatus()
        }
    }

    private func updateCanRecordStatus() {
        canRecord = MicrophoneService.shared.getActiveMicrophone() != nil
    }

    private func createTemporaryDirectoryIfNeeded() {
        do {
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            print("Failed to create temporary recordings directory: \(error)")
        }
    }

    private func playNotificationSound() {
        // Try to play using NSSound first
        guard let soundURL = Bundle.main.url(forResource: "notification", withExtension: "mp3") else {
            print("Failed to find notification sound file")
            // Fall back to system sound if notification.mp3 is not found
            NSSound.beep()
            return
        }

        if let sound = NSSound(contentsOf: soundURL, byReference: false) {
            // Set maximum volume to ensure it's audible
            sound.volume = 0.3
            sound.play()
            notificationSound = sound
        } else {
            print("Failed to create NSSound from URL, falling back to system beep")
            // Fall back to system beep if NSSound creation fails
            NSSound.beep()
        }
    }

    func startRecording() {
        guard canRecord else {
            print("Cannot start recording - no audio input available")
            return
        }

        if isRecording || isConnecting {
            print("stop recording while recording")
            _ = stopRecording()
        }

        if AppPreferences.shared.playSoundOnRecordStart {
            playNotificationSound()
        }

        let filename = Recording.fileName(for: UUID())
        let fileURL = temporaryDirectory.appendingPathComponent(filename)
        currentRecordingURL = fileURL

        print("start record file to \(fileURL)")

        #if os(macOS)
        if let activeMic = MicrophoneService.shared.getActiveMicrophone() {
            _ = MicrophoneService.shared.setAsSystemDefaultInput(activeMic)
            print("Set system default input to: \(activeMic.displayName)")

            if let deviceID = MicrophoneService.shared.getCoreAudioDeviceID(for: activeMic) {
                recordingDeviceID = deviceID
            }
        }
        #endif

        let requiresConnection = MicrophoneService.shared.isActiveMicrophoneRequiresConnection()
        updateRecordingState(isRecording: false, isConnecting: requiresConnection)
        startRecordingWithRecorder(fileURL: fileURL, monitorConnection: requiresConnection)
    }

    private func startRecordingWithRecorder(fileURL: URL, monitorConnection: Bool) {
        if let activeMic = MicrophoneService.shared.getActiveMicrophone() {
            let channelCount = MicrophoneService.shared.getInputChannelCount(for: activeMic)
            print("Recording with \(channelCount) input channel(s) from \(activeMic.displayName)")
        }

        do {
            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw TranscriptionError.audioConversionFailed
            }

            let file = try AVAudioFile(
                forWriting: fileURL,
                settings: inputFormat.settings,
                commonFormat: inputFormat.commonFormat,
                interleaved: inputFormat.isInterleaved
            )

            audioEngine = engine
            audioFile = file
            setCurrentInputLevel(0)

            inputNode.installTap(
                onBus: 0,
                bufferSize: 4096,
                format: inputFormat
            ) { [weak self] buffer, _ in
                guard let self else { return }
                do {
                    try self.audioFile?.write(from: buffer)
                } catch {
                    print("Failed to write audio buffer: \(error)")
                }

                self.updateInputLevel(from: buffer)
                if let copiedBuffer = Self.copyBuffer(buffer) {
                    self.audioBufferHandlerLock.lock()
                    let handler = self.audioBufferHandler
                    self.audioBufferHandlerLock.unlock()
                    handler?(copiedBuffer)
                }
            }

            engine.prepare()
            try engine.start()
            if monitorConnection {
                startConnectionMonitoring()
            } else {
                updateRecordingState(isRecording: true, isConnecting: false)
            }
            print("Recording started successfully")
        } catch {
            print("Failed to start recording: \(error)")
            audioEngine?.inputNode.removeTap(onBus: 0)
            audioEngine?.stop()
            audioEngine = nil
            audioFile = nil
            currentRecordingURL = nil
            updateRecordingState(isRecording: false, isConnecting: false)
        }
    }

    func stopRecording() -> URL? {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        audioFile = nil
        setCurrentInputLevel(0)
        updateRecordingState(isRecording: false, isConnecting: false)
        stopConnectionMonitoring()

        if let url = currentRecordingURL,
           let file = try? AVAudioFile(forReading: url),
           file.processingFormat.sampleRate > 0,
           Double(file.length) / file.processingFormat.sampleRate < 1.0
        {
            try? FileManager.default.removeItem(at: url)
            currentRecordingURL = nil
            return nil
        }

        let url = currentRecordingURL
        currentRecordingURL = nil
        return url
    }

    func cancelRecording() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        audioFile = nil
        setCurrentInputLevel(0)
        updateRecordingState(isRecording: false, isConnecting: false)
        stopConnectionMonitoring()

        if let url = currentRecordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        currentRecordingURL = nil
    }

    /// Current microphone input level normalized to 0...1, derived from the
    /// recorder's average power meter. Returns 0 when not actively recording.
    func currentInputLevel() -> Double {
        inputLevelLock.lock()
        defer { inputLevelLock.unlock() }
        return inputLevel
    }

    func setAudioBufferHandler(_ handler: ((AVAudioPCMBuffer) -> Void)?) {
        audioBufferHandlerLock.lock()
        audioBufferHandler = handler
        audioBufferHandlerLock.unlock()
    }


    func moveTemporaryRecording(from tempURL: URL, to finalURL: URL) throws {

        let directory = finalURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        try FileManager.default.moveItem(at: tempURL, to: finalURL)
    }

    func playRecording(url: URL) {
        // Stop current playback if any
        stopPlaying()

        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.delegate = self
            audioPlayer?.play()
            isPlaying = true
            currentlyPlayingURL = url
        } catch {
            print("Failed to play recording: \(error), url: \(url)")
            isPlaying = false
            currentlyPlayingURL = nil
        }
    }

    func stopPlaying() {
        audioPlayer?.stop()
        audioPlayer = nil
        isPlaying = false
        currentlyPlayingURL = nil
    }

    private func updateRecordingState(isRecording: Bool, isConnecting: Bool) {
        DispatchQueue.main.async {
            self.isRecording = isRecording
            self.isConnecting = isConnecting
        }
    }

    private func startConnectionMonitoring() {
        stopConnectionMonitoring()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        let initialFileSize: Int64 = 4096
        var growthCount = 0

        timer.setEventHandler { [weak self] in
            guard let self = self, self.audioEngine?.isRunning == true, let url = self.currentRecordingURL else { return }

            let currentFileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let totalGrowth = currentFileSize - initialFileSize

            if totalGrowth > 8000 {
                growthCount += 1
            }

            if growthCount >= 2 {
                self.stopConnectionMonitoring()
                self.updateRecordingState(isRecording: true, isConnecting: false)
            }
        }
        connectionCheckTimer = timer
        timer.resume()
    }

    private func stopConnectionMonitoring() {
        connectionCheckTimer?.cancel()
        connectionCheckTimer = nil
    }

    private func updateInputLevel(from buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else {
            setCurrentInputLevel(0)
            return
        }

        var sum = 0.0
        for index in 0..<Int(buffer.frameLength) {
            let sample = Double(channel[index])
            sum += sample * sample
        }
        let rms = sqrt(sum / Double(buffer.frameLength))
        setCurrentInputLevel(max(0, min(rms * 8, 1)))
    }

    private func setCurrentInputLevel(_ level: Double) {
        inputLevelLock.lock()
        inputLevel = level
        inputLevelLock.unlock()
    }

    static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: buffer.format,
            frameCapacity: buffer.frameLength
        ) else { return nil }
        copy.frameLength = buffer.frameLength

        let sourceBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard sourceBuffers.count == destinationBuffers.count else { return nil }

        for index in 0..<sourceBuffers.count {
            guard let source = sourceBuffers[index].mData,
                  let destination = destinationBuffers[index].mData else { continue }
            memcpy(destination, source, Int(sourceBuffers[index].mDataByteSize))
            destinationBuffers[index].mDataByteSize = sourceBuffers[index].mDataByteSize
        }
        return copy
    }
}

extension AudioRecorder: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        isPlaying = false
        currentlyPlayingURL = nil
    }
}
