import XCTest
import GRDB
@testable import Vokl

final class RecordingHistoryRevisionTests: XCTestCase {
    func testDelayedInitialPageCannotOverwriteNewerCommittedRevision() throws {
        let id = UUID()
        let timestamp = Date(timeIntervalSince1970: 100)
        let committed = recording(
            id: id,
            timestamp: timestamp,
            transcription: "new committed text",
            revision: 7
        )
        let staleFetch = recording(
            id: id,
            timestamp: timestamp,
            transcription: "stale fetched text",
            revision: 6
        )

        let merged = RecordingHistoryRevisionMerger.merge(
            current: [committed],
            fetched: [staleFetch]
        )

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(try XCTUnwrap(merged.first).revision, 7)
        XCTAssertEqual(merged.first?.transcription, "new committed text")
    }

    func testPaginationDeduplicatesRowsAndAcceptsOnlyLargerRevision() throws {
        let id = UUID()
        let timestamp = Date(timeIntervalSince1970: 100)
        let current = recording(
            id: id,
            timestamp: timestamp,
            transcription: "revision two",
            revision: 2
        )
        let equalFetched = recording(
            id: id,
            timestamp: timestamp,
            transcription: "equal but delayed",
            revision: 2
        )
        let newerFetched = recording(
            id: id,
            timestamp: timestamp,
            transcription: "revision three",
            revision: 3
        )

        let equalMerge = RecordingHistoryRevisionMerger.merge(
            current: [current],
            fetched: [equalFetched]
        )
        XCTAssertEqual(equalMerge.count, 1)
        XCTAssertEqual(equalMerge.first?.transcription, "revision two")

        let newerMerge = RecordingHistoryRevisionMerger.merge(
            current: equalMerge,
            fetched: [newerFetched]
        )
        XCTAssertEqual(newerMerge.count, 1)
        XCTAssertEqual(newerMerge.first?.revision, 3)
        XCTAssertEqual(newerMerge.first?.transcription, "revision three")
    }

    func testCommittedLedgerProtectsClearedPageFromDelayedFetch() {
        let id = UUID()
        let timestamp = Date(timeIntervalSince1970: 100)
        let committed = recording(
            id: id,
            timestamp: timestamp,
            transcription: "new committed text",
            revision: 7
        )
        let staleFetch = recording(
            id: id,
            timestamp: timestamp,
            transcription: "stale fetched text",
            revision: 6
        )

        let candidate = RecordingHistoryRevisionMerger.newest(
            existing: committed,
            candidate: staleFetch
        )
        let visibleRows = RecordingHistoryRevisionMerger.merge(
            current: [],
            fetched: [candidate]
        )

        XCTAssertEqual(visibleRows.first?.revision, 7)
        XCTAssertEqual(visibleRows.first?.transcription, "new committed text")
    }

    private func recording(
        id: UUID,
        timestamp: Date,
        transcription: String,
        revision: Int64
    ) -> Recording {
        Recording(
            id: id,
            timestamp: timestamp,
            fileName: Recording.fileName(for: id),
            transcription: transcription,
            duration: 1,
            status: .completed,
            progress: 1,
            revision: revision
        )
    }
}

final class TranscriptionRunIdentityTests: XCTestCase {
    func testCapturesOnlySuppliedTruthfulAppAndOSMetadata() {
        let identity = TranscriptionRunIdentity.from(
            bundleIdentifier: "com.example.Vokl",
            infoDictionary: [
                "CFBundleShortVersionString": " 5.1 ",
                "CFBundleVersion": " 240 "
            ],
            operatingSystemVersion: " Version 26.0 (Build 25A1) "
        )

        XCTAssertEqual(identity.appIdentifier, "com.example.Vokl")
        XCTAssertEqual(identity.appVersion, "5.1")
        XCTAssertEqual(identity.appBuild, "240")
        XCTAssertEqual(
            identity.operatingSystemVersion,
            "Version 26.0 (Build 25A1)"
        )
    }

    func testUnavailableBundleMetadataRemainsNil() {
        let identity = TranscriptionRunIdentity.from(
            bundleIdentifier: "  ",
            infoDictionary: [
                "CFBundleShortVersionString": "",
                "CFBundleVersion": 42
            ],
            operatingSystemVersion: "Version 26.0"
        )

        XCTAssertNil(identity.appIdentifier)
        XCTAssertNil(identity.appVersion)
        XCTAssertNil(identity.appBuild)
        XCTAssertEqual(identity.operatingSystemVersion, "Version 26.0")
    }

    func testRecordingRoundTripKeepsRunIdentityAndNilModelBuild() throws {
        let id = UUID()
        let source = Recording(
            id: id,
            timestamp: Date(timeIntervalSince1970: 100),
            fileName: Recording.fileName(for: id),
            transcription: "example",
            duration: 1,
            status: .completed,
            progress: 1,
            semanticEngineIdentifier: "Apple Foundation Models",
            semanticModelIdentifier: nil,
            runAppIdentifier: "com.example.Vokl",
            runAppVersion: "5.1",
            runAppBuild: "240",
            runOperatingSystemVersion: "Version 26.0 (Build 25A1)"
        )

        let decoded = try JSONDecoder().decode(
            Recording.self,
            from: JSONEncoder().encode(source)
        )

        XCTAssertEqual(decoded.runAppIdentifier, "com.example.Vokl")
        XCTAssertEqual(decoded.runAppVersion, "5.1")
        XCTAssertEqual(decoded.runAppBuild, "240")
        XCTAssertEqual(
            decoded.runOperatingSystemVersion,
            "Version 26.0 (Build 25A1)"
        )
        XCTAssertNil(decoded.semanticModelIdentifier)
    }

    @MainActor
    func testCompletedSemanticRunPersistsCurrentIdentityInHistoryRow() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let id = UUID()
        let pending = Recording(
            id: id,
            timestamp: Date(timeIntervalSince1970: 100),
            fileName: Recording.fileName(for: id),
            transcription: "",
            duration: 1,
            status: .pending,
            progress: 0
        )
        try await store.addRecordingSync(pending)
        let expectedIdentity = TranscriptionRunIdentity.current
        let processed = ProcessedTranscription(
            engineText: "engine text",
            deterministicText: "baseline text",
            finalText: "final text",
            semanticEditingOutcome: .unchangedClean,
            semanticCandidateText: nil,
            semanticEditingMode: .general,
            semanticPromptVersion: SemanticEditingPromptRevision.v5OperationSelector,
            validationReasonCodes: [],
            engineConfidence: nil,
            requestSnapshot: nil,
            semanticEditingDiagnostics: SemanticEditingDiagnostics(),
            semanticEngineIdentifier: "Apple Foundation Models",
            semanticModelIdentifier: nil,
            pipelineVersion: "prompt-v5-ops"
        )

        let completed = try await store.transitionRecording(
            id,
            expectedStatuses: [.pending],
            status: .completed,
            progress: 1,
            transcription: processed.finalText,
            processedTranscription: processed
        )

        XCTAssertEqual(completed.runAppIdentifier, expectedIdentity.appIdentifier)
        XCTAssertEqual(completed.runAppVersion, expectedIdentity.appVersion)
        XCTAssertEqual(completed.runAppBuild, expectedIdentity.appBuild)
        XCTAssertEqual(
            completed.runOperatingSystemVersion,
            expectedIdentity.operatingSystemVersion
        )
        XCTAssertNil(completed.semanticModelIdentifier)

        let persistedRows = try await store.fetchAllRecordings()
        let persisted = try XCTUnwrap(persistedRows.first { $0.id == id })
        XCTAssertEqual(persisted.runAppIdentifier, expectedIdentity.appIdentifier)
        XCTAssertEqual(persisted.runAppVersion, expectedIdentity.appVersion)
        XCTAssertEqual(persisted.runAppBuild, expectedIdentity.appBuild)
        XCTAssertEqual(
            persisted.runOperatingSystemVersion,
            expectedIdentity.operatingSystemVersion
        )
    }
}

@MainActor
final class RecordingRegenerationFailureTests: XCTestCase {
    func testRegenerationWaitsForQueueAndLiveProducersBeforePreparation() async throws {
        let queueProducer = RegenerationDrainLatch()
        let liveProducer = RegenerationDrainLatch()
        let preparation = RegenerationPreparationProbe()

        let task = Task { @MainActor in
            try await RecordingRegenerationDrainGate.waitThenPrepare(
                waitForQueueProducer: {
                    await queueProducer.wait()
                },
                waitForLiveDictationProducer: {
                    await liveProducer.wait()
                },
                prepare: {
                    await preparation.recordPreparation()
                    return "prepared"
                }
            )
        }

        await queueProducer.waitUntilEntered()
        let liveEnteredBeforeQueueDrain = await liveProducer.hasEntered
        let countBeforeQueueDrain = await preparation.count
        XCTAssertFalse(liveEnteredBeforeQueueDrain)
        XCTAssertEqual(countBeforeQueueDrain, 0)

        await queueProducer.release()
        await liveProducer.waitUntilEntered()
        let countBeforeLiveDrain = await preparation.count
        XCTAssertEqual(countBeforeLiveDrain, 0)

        await liveProducer.release()
        let result = try await task.value

        XCTAssertEqual(result, "prepared")
        let finalCount = await preparation.count
        XCTAssertEqual(finalCount, 1)
    }

    func testCanceledRegenerationCannotPrepareAfterQueueDrain() async {
        let queueProducer = RegenerationDrainLatch()
        let liveProducer = RegenerationDrainLatch()
        let preparation = RegenerationPreparationProbe()

        let task = Task { @MainActor in
            try await RecordingRegenerationDrainGate.waitThenPrepare(
                waitForQueueProducer: {
                    await queueProducer.wait()
                },
                waitForLiveDictationProducer: {
                    await liveProducer.wait()
                },
                prepare: {
                    await preparation.recordPreparation()
                    return "prepared"
                }
            )
        }

        await queueProducer.waitUntilEntered()
        task.cancel()
        await queueProducer.release()

        do {
            _ = try await task.value
            XCTFail("Canceled regeneration must not prepare the row")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }

        let liveEntered = await liveProducer.hasEntered
        let preparationCount = await preparation.count
        XCTAssertFalse(liveEntered)
        XCTAssertEqual(preparationCount, 0)
    }

    func testMissingAudioReturnsTypedFailureWithoutMutatingCompletedRow() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let original = completedRecording()
        try await store.addRecordingSync(original)

        do {
            try await RecordingRegenerationPreparer.prepare(
                recording: original,
                settingsSnapshot: TranscriptionSettingsSnapshot(settings: Settings()),
                resolvedSourceURL: nil,
                persistence: store
            )
            XCTFail("Expected missing-audio regeneration failure")
        } catch let error as RecordingRegenerationError {
            XCTAssertEqual(error, .audioFileNotFound(recordingID: original.id))
        }

        let rowsAfterFailure = try await store.fetchAllRecordings()
        let persisted = try XCTUnwrap(
            rowsAfterFailure.first { $0.id == original.id }
        )
        XCTAssertEqual(persisted, original)
    }

    func testPreparationFailureIsTypedAndLeavesExistingStateUntouched() async throws {
        let original = completedRecording()
        let persistence = FailingRegenerationPersistence(recording: original)

        do {
            try await RecordingRegenerationPreparer.prepare(
                recording: original,
                settingsSnapshot: TranscriptionSettingsSnapshot(settings: Settings()),
                resolvedSourceURL: URL(fileURLWithPath: "/tmp/regeneration-source.wav"),
                persistence: persistence
            )
            XCTFail("Expected preparation failure")
        } catch let error as RecordingRegenerationError {
            XCTAssertEqual(error, .preparationFailed(recordingID: original.id))
        }

        XCTAssertEqual(persistence.recording, original)
        XCTAssertEqual(persistence.preparationAttempts, 1)
    }

    func testPreparationCommitsSourceURLWithPendingTransition() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let original = completedRecording()
        try await store.addRecordingSync(original)
        let sourceURL = URL(fileURLWithPath: "/tmp/regeneration-source.wav")

        try await RecordingRegenerationPreparer.prepare(
            recording: original,
            settingsSnapshot: TranscriptionSettingsSnapshot(settings: Settings()),
            resolvedSourceURL: sourceURL,
            persistence: store
        )

        let rowsAfterPreparation = try await store.fetchAllRecordings()
        let persisted = try XCTUnwrap(
            rowsAfterPreparation.first { $0.id == original.id }
        )
        XCTAssertEqual(persisted.status, .pending)
        XCTAssertTrue(persisted.isRegeneration)
        XCTAssertEqual(persisted.sourceFileURL, sourceURL.path)
        XCTAssertEqual(persisted.transcription, original.transcription)
    }

    func testPreparationRejectsStaleAndActiveRegenerationAttempts() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let original = completedRecording()
        try await store.addRecordingSync(original)
        let sourceURL = URL(fileURLWithPath: "/tmp/regeneration-source.wav")
        let settings = TranscriptionSettingsSnapshot(settings: Settings())

        try await RecordingRegenerationPreparer.prepare(
            recording: original,
            settingsSnapshot: settings,
            resolvedSourceURL: sourceURL,
            persistence: store
        )
        let rowsAfterFirstPreparation = try await store.fetchAllRecordings()
        let pending = try XCTUnwrap(
            rowsAfterFirstPreparation.first { $0.id == original.id }
        )

        for staleOrActive in [original, pending] {
            do {
                try await RecordingRegenerationPreparer.prepare(
                    recording: staleOrActive,
                    settingsSnapshot: settings,
                    resolvedSourceURL: sourceURL,
                    persistence: store
                )
                XCTFail("Expected regeneration preparation to reject stale/active row")
            } catch let error as RecordingRegenerationError {
                XCTAssertEqual(
                    error,
                    .preparationFailed(recordingID: original.id)
                )
            }
        }

        let rowsAfterRejectedAttempts = try await store.fetchAllRecordings()
        let afterRejectedAttempts = try XCTUnwrap(
            rowsAfterRejectedAttempts.first { $0.id == original.id }
        )
        XCTAssertEqual(afterRejectedAttempts, pending)
    }

    private func completedRecording() -> Recording {
        let id = UUID()
        return Recording(
            id: id,
            timestamp: Date(timeIntervalSince1970: 100),
            fileName: Recording.fileName(for: id),
            transcription: "Existing transcript",
            duration: 1,
            status: .completed,
            progress: 1,
            sourceFileURL: "/tmp/original-source.wav"
        )
    }
}

private actor RegenerationDrainLatch {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    var hasEntered: Bool { entered }

    func wait() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor RegenerationPreparationProbe {
    private(set) var count = 0

    func recordPreparation() {
        count += 1
    }
}

@MainActor
private final class FailingRegenerationPersistence: RecordingRegenerationPersisting {
    private(set) var recording: Recording
    private(set) var preparationAttempts = 0

    init(recording: Recording) {
        self.recording = recording
    }

    func prepareRecordingForRegeneration(
        _ id: UUID,
        expectedRevision: Int64,
        settingsSnapshot: TranscriptionSettingsSnapshot,
        sourceURL: String?
    ) async throws -> Recording {
        preparationAttempts += 1
        throw StubRegenerationPersistenceError.unavailable
    }
}

private enum StubRegenerationPersistenceError: Error {
    case unavailable
}

final class SemanticEditingHistoryPresentationTests: XCTestCase {
    func testUnknownOutcomeAlwaysProducesExplicitWarning() {
        XCTAssertEqual(
            SemanticEditingHistoryPresentation.badge(outcome: "future.unrecognized"),
            SemanticEditingBadgePresentation(label: "Unknown outcome", isWarning: true)
        )
        XCTAssertNil(SemanticEditingHistoryPresentation.badge(outcome: "disabled"))
        XCTAssertEqual(
            SemanticEditingHistoryPresentation.badge(outcome: "unchangedClean"),
            SemanticEditingBadgePresentation(label: "Clean", isWarning: false)
        )
        XCTAssertEqual(
            SemanticEditingHistoryPresentation.badge(
                outcome: "edited",
                diagnosticsDecodeFailed: true
            ),
            SemanticEditingBadgePresentation(
                label: "Diagnostics unavailable",
                isWarning: true
            )
        )
    }

    func testMalformedAndUnsupportedDiagnosticsAreNotPresentedAsValid() throws {
        XCTAssertNil(SemanticEditingHistoryPresentation.diagnostics(
            from: Data("not-json".utf8)
        ))
        let unsupported = try JSONEncoder().encode(
            SemanticEditingDiagnostics(schemaVersion: 999)
        )
        XCTAssertNil(SemanticEditingHistoryPresentation.diagnostics(
            from: unsupported
        ))
    }

    func testRejectedHistoryUnifiesOperationASRFormattingAndGeneralDetails() {
        let snapshot = TranscriptSnapshot("Um test")
        let operation = SourceEditOperation(
            transportAliasID: "candidate-1",
            snapshotID: snapshot.id,
            kind: .mandatoryHesitation,
            sourceRange: NSRange(location: 0, length: 2),
            expectedSource: "Um",
            replacement: "",
            evidence: .exactHesitation(canonical: "um"),
            atomIndices: [0]
        )
        let diagnostics = SemanticEditingDiagnostics(
            rejectedOperationRecords: [
                SemanticEditingOperationRecord(
                    operation: operation,
                    rejectionCode: "ops.protectedIntersection"
                )
            ],
            rejected: [
                SemanticEditingDiagnosticDetail(
                    code: "ops.protectedIntersection",
                    operationID: operation.id,
                    chunkIndex: nil,
                    detail: nil
                ),
                SemanticEditingDiagnosticDetail(
                    code: "format.unsafeGap",
                    operationID: nil,
                    chunkIndex: nil,
                    detail: "2"
                ),
                SemanticEditingDiagnosticDetail(
                    code: "transport.malformedOutput",
                    operationID: nil,
                    chunkIndex: 3,
                    detail: nil
                )
            ],
            asrProposalRecords: [
                SemanticEditingASRProposalRecord(
                    sourceAtomIDs: [1],
                    replacementTokens: ["term"],
                    verifierAccepted: false,
                    accepted: false,
                    decisionCode: "asr.verifierRejected"
                )
            ]
        )

        let lines = SemanticEditingHistoryPresentation.rejectionLines(
            diagnostics: diagnostics
        )

        XCTAssertEqual(lines.filter { $0.hasPrefix("Operation ") }.count, 1)
        XCTAssertTrue(lines.contains("Operation candidate-1 · ops.protectedIntersection"))
        XCTAssertTrue(lines.contains("ASR atoms [1] · asr.verifierRejected"))
        XCTAssertTrue(lines.contains("Formatting gap 2 · format.unsafeGap"))
        XCTAssertTrue(lines.contains("Diagnostic chunk 3 · transport.malformedOutput"))
    }
}
