import XCTest
@testable import Vokl

private actor EngineLifecycleProbe {
    struct Snapshot: Sendable {
        let created: Int
        let initialized: Int
        let transcribed: Int
        let released: Int
        let configurations: [TranscriptionEngineConfiguration]
    }

    private let initializationDelayNanoseconds: UInt64
    private var created = 0
    private var initialized = 0
    private var transcribed = 0
    private var released = 0
    private var configurations: [TranscriptionEngineConfiguration] = []

    init(initializationDelayNanoseconds: UInt64 = 0) {
        self.initializationDelayNanoseconds = initializationDelayNanoseconds
    }

    func makeEngine(
        configuration: TranscriptionEngineConfiguration
    ) -> ProbeTranscriptionEngine {
        created += 1
        configurations.append(configuration)
        return ProbeTranscriptionEngine(probe: self)
    }

    func recordInitialization() async throws {
        initialized += 1
        if initializationDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: initializationDelayNanoseconds)
        }
    }

    func recordTranscription() {
        transcribed += 1
    }

    func recordRelease() {
        released += 1
    }

    func snapshot() -> Snapshot {
        Snapshot(
            created: created,
            initialized: initialized,
            transcribed: transcribed,
            released: released,
            configurations: configurations
        )
    }
}

private final class ProbeTranscriptionEngine: TranscriptionEngine, @unchecked Sendable {
    let engineName = "probe"
    var isModelLoaded: Bool { true }

    private let probe: EngineLifecycleProbe

    init(probe: EngineLifecycleProbe) {
        self.probe = probe
    }

    func initialize() async throws {
        try await probe.recordInitialization()
    }

    func transcribeAudio(url: URL, settings: Settings) async throws -> EngineTranscript {
        await probe.recordTranscription()
        return EngineTranscript(
            text: "Memory-safe transcript.",
            detectedSpeech: true,
            outputLanguageCode: "en",
            localeProvenance: .engineKnown
        )
    }

    func cancelTranscription() {}

    func releaseResources() async {
        await probe.recordRelease()
    }

    func getSupportedLanguages() -> [String] {
        ["en"]
    }
}

@MainActor
final class TranscriptionServiceMemoryTests: XCTestCase {
    func testEngineLoadingIsLazyAndSingleFlight() async {
        let probe = EngineLifecycleProbe(initializationDelayNanoseconds: 50_000_000)
        let service = makeService(probe: probe)

        XCTAssertFalse(service.hasLoadedEngine)
        let initialSnapshot = await probe.snapshot()
        XCTAssertEqual(initialSnapshot.created, 0)

        for _ in 0..<10 {
            service.prepareForRecording()
        }

        let loaded = await waitUntil {
            service.hasLoadedEngine && !service.isLoading
        }
        XCTAssertTrue(loaded)

        let loadedSnapshot = await probe.snapshot()
        XCTAssertEqual(loadedSnapshot.created, 1)
        XCTAssertEqual(loadedSnapshot.initialized, 1)

        service.prepareForRecording()
        let repeatedPreparationSnapshot = await probe.snapshot()
        XCTAssertEqual(repeatedPreparationSnapshot.created, 1)

        service.cancelRecordingPreparation()
        service.unloadEngine()
        let released = await waitUntil {
            let snapshot = await probe.snapshot()
            return snapshot.released == 1
        }
        XCTAssertTrue(released)
        XCTAssertFalse(service.hasLoadedEngine)
    }

    func testCompletedTranscriptionEvictsEngineAfterIdleDelay() async throws {
        let probe = EngineLifecycleProbe()
        let service = makeService(
            probe: probe,
            idleUnloadNanoseconds: 50_000_000
        )
        var settings = Settings()
        settings.removeFillerWords = false
        settings.semanticEditingEnabled = false

        let result = try await service.transcribeAudio(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("memory-test.wav"),
            settings: settings,
            purpose: .dictation
        )

        XCTAssertEqual(result.transcript?.finalText, "Memory-safe transcript.")
        let transcriptionSnapshot = await probe.snapshot()
        XCTAssertEqual(transcriptionSnapshot.transcribed, 1)

        let evicted = await waitUntil {
            let snapshot = await probe.snapshot()
            return !service.hasLoadedEngine && snapshot.released == 1
        }
        XCTAssertTrue(evicted)
    }

    func testModelChangeDuringLoadSerializesReplacement() async {
        let probe = EngineLifecycleProbe(initializationDelayNanoseconds: 100_000_000)
        let service = makeService(probe: probe)

        service.prepareForRecording()
        let firstLoadStarted = await waitUntil {
            let snapshot = await probe.snapshot()
            return snapshot.initialized == 1
        }
        XCTAssertTrue(firstLoadStarted)

        service.reloadEngine()
        service.prepareForRecording()

        let replacementLoaded = await waitUntil {
            let snapshot = await probe.snapshot()
            return service.hasLoadedEngine
                && snapshot.created == 2
                && snapshot.initialized == 2
                && snapshot.released == 1
        }
        XCTAssertTrue(replacementLoaded)

        service.cancelRecordingPreparation()
        service.unloadEngine()
        let allReleased = await waitUntil {
            let snapshot = await probe.snapshot()
            return snapshot.released == 2
        }
        XCTAssertTrue(allReleased)
    }

    func testTranscriptionRequestLoadsItsCapturedEngineAndModel() async throws {
        let probe = EngineLifecycleProbe()
        let service = makeService(probe: probe)
        var prepared = Settings()
        prepared.selectedEngine = "fluidaudio"
        prepared.fluidAudioModelVersion = "v3"
        service.prepareForRecording(settings: prepared)
        let preparedEngineLoaded = await waitUntil { service.hasLoadedEngine }
        XCTAssertTrue(preparedEngineLoaded)

        var restored = Settings()
        restored.selectedEngine = "whisper"
        restored.whisperModelPath = "/models/recorded-whisper.bin"
        restored.semanticEditingEnabled = false
        restored.removeFillerWords = false
        _ = try await service.transcribeAudio(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("captured-engine-test.wav"),
            settings: restored,
            purpose: .fileImport
        )

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.configurations.map(\.identifier), ["fluidaudio", "whisper"])
        XCTAssertEqual(
            snapshot.configurations.last?.whisperModelPath,
            "/models/recorded-whisper.bin"
        )
        XCTAssertEqual(snapshot.released, 1)
    }

    private func makeService(
        probe: EngineLifecycleProbe,
        idleUnloadNanoseconds: UInt64 = 5_000_000_000
    ) -> TranscriptionService {
        TranscriptionService(
            idleUnloadNanoseconds: idleUnloadNanoseconds,
            engineFactory: { configuration in
                await probe.makeEngine(configuration: configuration)
            }
        )
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }
}
