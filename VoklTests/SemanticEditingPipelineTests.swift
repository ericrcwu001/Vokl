import XCTest
@testable import Vokl

private actor RecordingSemanticEditingService: SemanticEditingService {
    enum Behavior: Sendable {
        case returnText(String)
        case returnResponse(SemanticEditingResponse)
        case fail
        case wait
    }

    let reportedAvailability: SemanticEditingAvailability
    let behavior: Behavior
    private(set) var requests: [SemanticEditingRequest] = []

    init(
        availability: SemanticEditingAvailability = .available,
        behavior: Behavior
    ) {
        self.reportedAvailability = availability
        self.behavior = behavior
    }

    func availability(for locale: Locale) async -> SemanticEditingAvailability {
        reportedAvailability
    }

    func edit(_ request: SemanticEditingRequest) async throws -> SemanticEditingResponse {
        requests.append(request)
        switch behavior {
        case .returnText(let text):
            return SemanticEditingResponse(text: text)
        case .returnResponse(let response):
            return response
        case .fail:
            throw SemanticEditingError.timedOut
        case .wait:
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return SemanticEditingResponse(text: request.text)
        }
    }

    func requestCount() -> Int {
        requests.count
    }

    func lastRequest() -> SemanticEditingRequest? {
        requests.last
    }
}

private actor RecordingShadowRecorder: SemanticEditingShadowRecording {
    private var records: [SemanticEditingShadowRecord] = []
    private var waiter: CheckedContinuation<SemanticEditingShadowRecord, Never>?

    func append(_ record: SemanticEditingShadowRecord) async throws {
        records.append(record)
        waiter?.resume(returning: record)
        waiter = nil
    }

    func nextRecord() async -> SemanticEditingShadowRecord {
        if let record = records.first { return record }
        return await withCheckedContinuation { waiter = $0 }
    }
}

final class SemanticEditingPipelineTests: XCTestCase {
    func testProductionPipelineStoredValuesResolveToV5WithV4Rollback() {
        XCTAssertEqual(SemanticEditingPipelineSelection.productionDefault, .v5)
        XCTAssertEqual(SemanticEditingPipelineSelection.storedValue(nil), .v5)
        XCTAssertEqual(
            SemanticEditingPipelineSelection.storedValue("unknown-version"),
            .v5
        )
        XCTAssertEqual(
            SemanticEditingPipelineSelection.storedValue("prompt-v4-rewrite"),
            .v4
        )
        XCTAssertEqual(
            SemanticEditingPipelineSelection.storedValue("prompt-v5-ops-shadow"),
            .v5Shadow
        )
        XCTAssertEqual(
            SemanticEditingPipelineSelection.storedValue("prompt-v5-ops"),
            .v5
        )
    }

    func testShadowFlagDeliversV4AndPersistsOnlyBackgroundEvidence() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Original text.")
        )
        let recorder = RecordingShadowRecorder()
        let pipeline = TranscriptProcessingPipeline(
            semanticEditingService: editor,
            shadowSemanticEditingService: editor,
            shadowRecorder: recorder
        )
        var settings = semanticSettings()
        settings.semanticEditingPipelineVersion = .v5Shadow

        let outcome = try await pipeline.process(
            transcript("Original text."),
            settings: settings,
            purpose: .dictation
        )
        let delivered = try XCTUnwrap(outcome.transcript)
        XCTAssertEqual(delivered.pipelineVersion, SemanticEditingPipelineVersion.v4)

        let shadowRecord = await recorder.nextRecord()
        XCTAssertEqual(
            shadowRecord.deliveredPipelineVersion,
            SemanticEditingPipelineVersion.v4
        )
        XCTAssertEqual(
            shadowRecord.shadowPipelineVersion,
            SemanticEditingPipelineVersion.v5
        )
        XCTAssertEqual(
            shadowRecord.shadowPromptRevision,
            SemanticEditingPromptRevision.v5OperationSelector
        )
        XCTAssertEqual(shadowRecord.schemaVersion, 2)
        XCTAssertEqual(shadowRecord.exactOutputMatch, true)
        XCTAssertEqual(shadowRecord.sourceSHA256.count, 64)
        let requestCount = await editor.requestCount()
        XCTAssertEqual(requestCount, 2)
    }

    func testShadowStoreBoundsRetentionRestrictsPermissionsAndOmitsSourceText() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory.appendingPathComponent(
            "semantic-shadow-store-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fileManager.removeItem(at: temporaryRoot) }
        let directory = temporaryRoot.appendingPathComponent(
            "private",
            isDirectory: true
        )
        let fileURL = directory.appendingPathComponent("records.json")
        let store = SemanticEditingShadowStore(
            fileManager: fileManager,
            fileURL: fileURL,
            maximumRecordCount: 2
        )
        let runIDs = try [
            "00000000-0000-0000-0000-000000000001",
            "00000000-0000-0000-0000-000000000002",
            "00000000-0000-0000-0000-000000000003",
        ].map { try XCTUnwrap(UUID(uuidString: $0)) }
        let sourceSentinels = [
            "source-text-sentinel-one",
            "source-text-sentinel-two",
            "source-text-sentinel-three",
        ]

        for index in runIDs.indices {
            let record = SemanticEditingShadowRecord(
                sourceText: sourceSentinels[index],
                delivered: .noSpeech,
                shadow: nil,
                errorCode: nil,
                startedAt: Date(timeIntervalSince1970: Double(index)),
                elapsedMilliseconds: index,
                runID: runIDs[index]
            )
            try await store.append(record)
        }

        let data = try Data(contentsOf: fileURL)
        let serialized = try XCTUnwrap(String(data: data, encoding: .utf8))
        for sentinel in sourceSentinels {
            XCTAssertFalse(serialized.contains(sentinel))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = try decoder.decode(
            [SemanticEditingShadowRecord].self,
            from: data
        )
        XCTAssertEqual(records.map(\.runID), Array(runIDs.suffix(2)))

        let directoryMode = try XCTUnwrap(
            fileManager.attributesOfItem(atPath: directory.path)[.posixPermissions]
                as? NSNumber
        ).intValue & 0o777
        let fileMode = try XCTUnwrap(
            fileManager.attributesOfItem(atPath: fileURL.path)[.posixPermissions]
                as? NSNumber
        ).intValue & 0o777
        XCTAssertEqual(directoryMode, 0o700)
        XCTAssertEqual(fileMode, 0o600)
    }

    func testFailedShadowRecordPersistsAttemptedPromptProvenance() {
        let record = SemanticEditingShadowRecord(
            sourceText: "private source",
            delivered: .noSpeech,
            shadow: nil,
            errorCode: "generationFailed",
            startedAt: Date(timeIntervalSince1970: 0),
            elapsedMilliseconds: 1,
            attemptedShadowPipelineVersion: SemanticEditingPipelineVersion.v5,
            attemptedShadowPromptRevision:
                SemanticEditingPromptRevision.v5OperationSelector
        )

        XCTAssertEqual(record.schemaVersion, 2)
        XCTAssertEqual(
            record.shadowPipelineVersion,
            SemanticEditingPipelineVersion.v5
        )
        XCTAssertEqual(
            record.shadowPromptRevision,
            SemanticEditingPromptRevision.v5OperationSelector
        )
    }

    func testV4FlagUsesRollbackRequestAndPersistsVersion() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Original text.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingPipelineVersion = .v4

        let outcome = try await pipeline.process(
            transcript("Original text."),
            settings: settings,
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)
        let capturedRequest = await editor.lastRequest()
        let request = try XCTUnwrap(capturedRequest)

        XCTAssertEqual(request.pipelineVersion, SemanticEditingPipelineVersion.v4)
        XCTAssertTrue(request.mandatoryOperations.isEmpty)
        XCTAssertTrue(request.optionalOperations.isEmpty)
        XCTAssertEqual(result.pipelineVersion, SemanticEditingPipelineVersion.v4)
        XCTAssertEqual(result.semanticPromptVersion, "general-v4")
        XCTAssertEqual(result.semanticEditingOutcome, .unchanged)
    }

    func testProductionDefaultRequestUsesSourceFirstV5Pipeline() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("We should ship Friday.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingPipelineVersion =
            SemanticEditingPipelineSelection.storedValue(nil)
        let outcome = try await pipeline.process(
            transcript("Um, we should ship Tuesday, no, Friday."),
            settings: settings,
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.deterministicText, "We should ship Tuesday, no, Friday.")
        XCTAssertEqual(result.finalText, "We should ship Friday.")
        XCTAssertEqual(result.semanticEditingOutcome, .edited)
        XCTAssertEqual(result.semanticCandidateText, "We should ship Friday.")
        XCTAssertEqual(result.semanticEditingMode, .general)
        XCTAssertEqual(
            result.semanticPromptVersion,
            SemanticEditingPromptRevision.v5OperationSelector
        )
        XCTAssertTrue(result.validationReasonCodes.isEmpty)
        let requestCount = await editor.requestCount()
        XCTAssertEqual(requestCount, 1)
        let request = await editor.lastRequest()
        XCTAssertEqual(request?.mode, .general)
        XCTAssertEqual(request?.pipelineVersion, SemanticEditingPipelineVersion.v5)
    }

    func testFileImportSkipsSemanticEditor() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Edited text.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        let outcome = try await pipeline.process(
            transcript("Original text."),
            settings: semanticSettings(),
            purpose: .fileImport
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "Original text.")
        let requestCount = await editor.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testUnknownLanguageSkipsSemanticEditor() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Edited text.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        let unknownTranscript = EngineTranscript(
            text: "Original text.",
            detectedSpeech: true,
            outputLanguageCode: nil,
            localeProvenance: .unknown
        )
        let outcome = try await pipeline.process(
            unknownTranscript,
            settings: semanticSettings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "Original text.")
        XCTAssertEqual(result.semanticEditingOutcome, .notEligible(.unknownLanguage))
        let requestCount = await editor.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testTextInferredLanguageCannotActivateV5CleanupOrEditor() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Edited text.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        let inferredTranscript = EngineTranscript(
            text: "Um, ship now.",
            detectedSpeech: true,
            outputLanguageCode: "en",
            localeProvenance: .textInferred
        )

        let outcome = try await pipeline.process(
            inferredTranscript,
            settings: semanticSettings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.deterministicText, "Um, ship now.")
        XCTAssertEqual(result.finalText, "Um, ship now.")
        XCTAssertEqual(result.semanticEditingOutcome, .notEligible(.unknownLanguage))
        let requestCount = await editor.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testFluidAudioAutoLanguageInferenceHasTruthfulProvenance() {
        var settings = Settings()
        settings.selectedLanguage = "auto"

        let metadata = FluidAudioEngine.resolvedLanguageMetadata(
            text: "This transcript is long enough for stable language inference.",
            settings: settings,
            loadedModelIsEnglishOnly: false
        )

        XCTAssertNotNil(metadata.code)
        XCTAssertEqual(metadata.provenance, .textInferred)
        XCTAssertFalse(metadata.provenance.permitsLanguageSpecificSemanticEditing)
    }

    func testSemanticFailureFallsBackToDeterministicText() async throws {
        let editor = RecordingSemanticEditingService(behavior: .fail)
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        let outcome = try await pipeline.process(
            transcript("Um, this should remain."),
            settings: semanticSettings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.deterministicText, "This should remain.")
        XCTAssertEqual(result.finalText, "This should remain.")
        if case .fallback = result.semanticEditingOutcome {
            // Expected.
        } else {
            XCTFail("Expected semantic editing fallback")
        }
    }

    func testPromptModeIsForwarded() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Do not summarize. Return only JSON.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .prompt

        _ = try await pipeline.process(
            transcript("Do not summarize. Return only JSON."),
            settings: settings,
            purpose: .dictation
        )

        let request = await editor.lastRequest()
        XCTAssertEqual(request?.mode, .prompt)
    }

    func testPipelineCarriesEngineConfidenceIntoDiagnostics() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Ready to ship.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        let engineTranscript = EngineTranscript(
            text: "Ready to ship.",
            detectedSpeech: true,
            outputLanguageCode: "en",
            localeProvenance: .engineKnown,
            confidence: 0.82,
            tokenEvidence: [
                EngineTranscriptTokenEvidence(
                    token: "Ready",
                    confidence: 0.91,
                    startTime: 0,
                    endTime: 0.3
                )
            ]
        )

        let outcome = try await pipeline.process(
            engineTranscript,
            settings: semanticSettings(),
            purpose: .dictation
        )

        XCTAssertEqual(outcome.transcript?.engineConfidence, 0.82)
    }

    func testGlossaryIsForwardedToSemanticEditor() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Use FinePhrase for training.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .prompt
        settings.semanticEditingGlossary = ["FinePhrase"]

        _ = try await pipeline.process(
            transcript("Use find phrase for training."),
            settings: settings,
            purpose: .dictation
        )

        let request = await editor.lastRequest()
        XCTAssertEqual(request?.glossaryTerms, ["FinePhrase"])
    }

    func testPipelineRestoresUnsafeHunkAndKeepsSafeFormatting() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Ship 15 copies tomorrow, and email Alex.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .prompt

        let outcome = try await pipeline.process(
            transcript("Ship 50 copies tomorrow and email Alex."),
            settings: settings,
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "Ship 50 copies tomorrow, and email Alex.")
        guard case .sanitized(let summary) = result.semanticEditingOutcome else {
            return XCTFail("Expected sanitized outcome")
        }
        XCTAssertEqual(summary.revertedChangeCount, 1)
        XCTAssertFalse(summary.preservedOriginal)
        XCTAssertEqual(summary.reasons.first?.logCode, "protectedLiteralChanged")
        XCTAssertEqual(result.semanticCandidateText, "Ship 15 copies tomorrow, and email Alex.")
        XCTAssertEqual(result.semanticEditingMode, .prompt)
        XCTAssertEqual(
            result.semanticPromptVersion,
            SemanticEditingPromptRevision.v5OperationSelector
        )
        XCTAssertEqual(result.validationReasonCodes, ["protectedLiteralChanged"])
    }

    func testPipelineMarksFullyRestoredEditAsPreservedOriginal() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Ship 15 copies tomorrow.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .prompt

        let outcome = try await pipeline.process(
            transcript("Ship 50 copies tomorrow."),
            settings: settings,
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "Ship 50 copies tomorrow.")
        guard case .sanitized(let summary) = result.semanticEditingOutcome else {
            return XCTFail("Expected sanitized outcome")
        }
        XCTAssertTrue(summary.preservedOriginal)
    }

    func testPipelineRecordsDecodedBoundaryEchoAsUnchangedTransportEvent() async throws {
        let source = "We should ship Friday."
        let raw = """
        --- BEGIN SOURCE TRANSCRIPT ---
        \(source)
        --- END SOURCE TRANSCRIPT ---
        """
        let editor = RecordingSemanticEditingService(
            behavior: .returnResponse(SemanticEditingResponse(
                text: source,
                rawText: raw,
                transportDiagnosticCodes: [
                    SemanticEditingTransportDiagnostic.boundaryEcho.rawValue,
                    SemanticEditingTransportDiagnostic.retryAfterBoundaryEcho.rawValue
                ]
            ))
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)

        let outcome = try await pipeline.process(
            transcript(source),
            settings: semanticSettings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, source)
        XCTAssertEqual(result.semanticEditingOutcome, .unchangedClean)
        XCTAssertEqual(result.semanticCandidateText, raw)
        XCTAssertEqual(result.validationReasonCodes, [
            "transport.boundaryEcho",
            "transport.retryAfterBoundaryEcho"
        ])
    }

    func testPipelineValidatesChunksIndependentlyAndKeepsSafeChunks() async throws {
        let source = "First sentence Ship 50 copies tomorrow."
        let response = SemanticEditingResponse(
            text: "First sentence. Ship 15 copies tomorrow!",
            validationPlan: SemanticEditingValidationPlan(
                leadingSeparator: "",
                chunks: [
                    SemanticEditingValidationChunk(
                        source: "First sentence",
                        candidate: "First sentence.",
                        separatorAfter: " ",
                        scope: .chunk(index: 0, count: 2)
                    ),
                    SemanticEditingValidationChunk(
                        source: "Ship 50 copies tomorrow.",
                        candidate: "Ship 15 copies tomorrow!",
                        separatorAfter: "",
                        scope: .chunk(index: 1, count: 2)
                    )
                ]
            )
        )
        let editor = RecordingSemanticEditingService(behavior: .returnResponse(response))
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)

        let outcome = try await pipeline.process(
            transcript(source),
            settings: semanticSettings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "First sentence. Ship 50 copies tomorrow!")
        guard case .sanitized(let summary) = result.semanticEditingOutcome else {
            return XCTFail("Expected chunk-local sanitization")
        }
        XCTAssertEqual(summary.revertedChangeCount, 1)
        XCTAssertFalse(summary.preservedOriginal)
    }

    func testPipelineRestoresOnlyAChunkWhoseValidationThrows() async throws {
        let source = "First sentence Second sentence."
        let response = SemanticEditingResponse(
            text: "First sentence. ",
            validationPlan: SemanticEditingValidationPlan(
                leadingSeparator: "",
                chunks: [
                    SemanticEditingValidationChunk(
                        source: "First sentence",
                        candidate: "First sentence.",
                        separatorAfter: " ",
                        scope: .chunk(index: 0, count: 2)
                    ),
                    SemanticEditingValidationChunk(
                        source: "Second sentence.",
                        candidate: "",
                        separatorAfter: "",
                        scope: .chunk(index: 1, count: 2)
                    )
                ]
            )
        )
        let editor = RecordingSemanticEditingService(behavior: .returnResponse(response))
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)

        let outcome = try await pipeline.process(
            transcript(source),
            settings: semanticSettings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "First sentence. Second sentence.")
        guard case .sanitized(let summary) = result.semanticEditingOutcome else {
            return XCTFail("Expected chunk-local restoration")
        }
        XCTAssertEqual(summary.revertedChangeCount, 1)
        XCTAssertEqual(summary.reasons, [.emptyOutput])
        XCTAssertFalse(summary.preservedOriginal)
    }

    func testPipelinePreservesTransportDiagnosticsWhenValidationFallsBack() async throws {
        let source = "Keep this sentence."
        let raw = "--- BEGIN SOURCE TRANSCRIPT ---"
        let editor = RecordingSemanticEditingService(
            behavior: .returnResponse(SemanticEditingResponse(
                text: "",
                rawText: raw,
                transportDiagnosticCodes: [
                    SemanticEditingTransportDiagnostic.malformedBoundaryEnvelope.rawValue
                ]
            ))
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)

        let outcome = try await pipeline.process(
            transcript(source),
            settings: semanticSettings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, source)
        XCTAssertEqual(result.semanticCandidateText, raw)
        XCTAssertEqual(result.validationReasonCodes, [
            SemanticEditingTransportDiagnostic.malformedBoundaryEnvelope.rawValue
        ])
        guard case .fallback(.validationFailed(.emptyOutput)) = result.semanticEditingOutcome else {
            return XCTFail("Expected validation fallback")
        }
    }

    func testCreativeProseBypassesDeterministicFillerRemoval() async throws {
        let source = #"She said, "Um, safe token x.""#
        let editor = RecordingSemanticEditingService(behavior: .returnText(source))
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .creativeProse

        let outcome = try await pipeline.process(
            transcript(source),
            settings: settings,
            purpose: .dictation
        )

        XCTAssertEqual(outcome.transcript?.deterministicText, source)
        let request = await editor.lastRequest()
        XCTAssertEqual(request?.text, source)
    }

    func testPromptFailurePreservesRequestedFillerLiteral() async throws {
        let source = #"Return the exact word "um" and nothing else."#
        let editor = RecordingSemanticEditingService(behavior: .fail)
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .prompt

        let outcome = try await pipeline.process(
            transcript(source),
            settings: settings,
            purpose: .dictation
        )

        XCTAssertEqual(outcome.transcript?.deterministicText, source)
        XCTAssertEqual(outcome.transcript?.finalText, source)
    }

    func testCreativeProseFailureKeepsProtectedBaselineAndRemovesUnquotedHesitation() async throws {
        let source = "Um, she said, and then the room went quiet."
        let editor = RecordingSemanticEditingService(behavior: .fail)
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .creativeProse

        let outcome = try await pipeline.process(
            transcript(source),
            settings: settings,
            purpose: .dictation
        )

        XCTAssertEqual(
            outcome.transcript?.deterministicText,
            "She said, and then the room went quiet."
        )
        XCTAssertEqual(
            outcome.transcript?.finalText,
            "She said, and then the room went quiet."
        )
    }

    func testSpecializedProfilesRequireEvaluatedEnglishLocale() async throws {
        let editor = RecordingSemanticEditingService(
            behavior: .returnText("Texte modifié.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        var settings = semanticSettings()
        settings.semanticEditingMode = .prompt
        let french = EngineTranscript(
            text: "Texte original.",
            detectedSpeech: true,
            outputLanguageCode: "fr",
            localeProvenance: .explicit
        )

        let outcome = try await pipeline.process(
            french,
            settings: settings,
            purpose: .dictation
        )

        XCTAssertEqual(
            outcome.transcript?.semanticEditingOutcome,
            .notEligible(.unsupportedProfileLocale)
        )
        let requestCount = await editor.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testCancellationPropagatesWithoutFallback() async {
        let editor = RecordingSemanticEditingService(behavior: .wait)
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        let task = Task {
            try await pipeline.process(
                transcript("Please edit this text."),
                settings: semanticSettings(),
                purpose: .dictation
            )
        }

        while await editor.requestCount() == 0 {
            await Task.yield()
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testSilenceReturnsNonTextOutcome() async throws {
        let editor = RecordingSemanticEditingService(behavior: .returnText("Should not run"))
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: editor)
        let silence = EngineTranscript(
            text: "",
            detectedSpeech: false,
            outputLanguageCode: nil,
            localeProvenance: .unknown
        )

        let outcome = try await pipeline.process(
            silence,
            settings: semanticSettings(),
            purpose: .dictation
        )

        XCTAssertEqual(outcome, .noSpeech)
        let requestCount = await editor.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    private func transcript(_ text: String) -> EngineTranscript {
        EngineTranscript(
            text: text,
            detectedSpeech: true,
            outputLanguageCode: "en",
            localeProvenance: .explicit
        )
    }

    private func semanticSettings() -> Settings {
        var settings = Settings()
        settings.selectedEngine = "whisper"
        settings.selectedLanguage = "en"
        settings.translateToEnglish = false
        settings.showTimestamps = false
        settings.removeFillerWords = true
        settings.semanticEditingEnabled = true
        settings.semanticEditingMode = .general
        settings.semanticEditingPipelineVersion = .v5
        return settings
    }
}

final class TranscriptChunkerTests: XCTestCase {
    func testSplitsLongTranscriptWithinBudgetAndPreservesSourceExactly() throws {
        let chunker = TranscriptChunker(maximumChunks: 8)
        let text = "  First paragraph has a sentence. Another sentence.\n\n- First item\n- Second item\n\nFinal paragraph.  "

        let plan = try chunker.plan(for: text, maximumEstimatedTokens: 18)

        XCTAssertGreaterThan(plan.chunks.count, 1)
        XCTAssertTrue(plan.chunks.allSatisfy {
            chunker.estimatedTokenCount($0.source) <= 18
        })
        XCTAssertEqual(plan.reconstructedSource, text)
        XCTAssertEqual(plan.assemble(plan.chunks.map(\.source)), text)
    }

    func testCJKUsesConservativeTokenEstimate() {
        let chunker = TranscriptChunker()
        XCTAssertEqual(chunker.estimatedTokenCount("你好世界"), 4)
    }

    func testOtherNonASCIIScriptsUseConservativeTokenEstimate() {
        let chunker = TranscriptChunker()
        XCTAssertEqual(chunker.estimatedTokenCount("Привет"), 6)
    }

    func testRejectsDenseTextWithoutSafeBoundary() {
        let chunker = TranscriptChunker(maximumChunks: 8)
        let text = String(repeating: "这是一个很长的转录句子", count: 8)

        XCTAssertThrowsError(
            try chunker.plan(for: text, maximumEstimatedTokens: 20)
        )
    }

    func testRejectsTranscriptThatNeedsTooManyChunks() {
        let chunker = TranscriptChunker(maximumChunks: 2)
        let text = (1...20)
            .map { "Sentence \($0) is deliberately long enough to split." }
            .joined(separator: " ")

        XCTAssertThrowsError(
            try chunker.plan(for: text, maximumEstimatedTokens: 12)
        ) { error in
            guard case SemanticEditingError.tooLong = error else {
                return XCTFail("Expected tooLong, got \(error)")
            }
        }
    }

    func testDoesNotSplitInsideFencedCode() {
        let chunker = TranscriptChunker(maximumChunks: 3)
        let text = """
        Intro sentence.
        ```swift
        let first = makeValue()
        let second = transform(first)
        ```
        Final sentence.
        """

        XCTAssertThrowsError(
            try chunker.plan(for: text, maximumEstimatedTokens: 12)
        )
    }

    func testDoesNotSplitInsideTildeFencedCode() {
        let chunker = TranscriptChunker(maximumChunks: 3)
        let text = """
        Intro sentence.
        ~~~
        if user != nil {
            return true/false
        }
        ~~~
        Final sentence.
        """

        XCTAssertThrowsError(
            try chunker.plan(for: text, maximumEstimatedTokens: 10)
        )
    }

    func testPreservesCRLFTabsAndBlankLinesExactly() throws {
        let chunker = TranscriptChunker(maximumChunks: 3)
        let text = "\tFirst sentence.\r\n\r\n\tSecond sentence.\r\n"

        let plan = try chunker.plan(for: text, maximumEstimatedTokens: 12)

        XCTAssertEqual(plan.reconstructedSource, text)
    }
}

final class TranscriptEditValidatorTests: XCTestCase {
    private let validator = TranscriptEditValidator()

    func testAcceptsConservativeEditWithProtectedValues() throws {
        try validator.validate(
            source: "Email me at user@example.com on 7/21 about build_42.",
            candidate: "Email me at user@example.com on 7/21 about build_42!"
        )
    }

    func testGeneralRejectsEventReordering() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Alice approves production, then Bob deploys it after review while the team records every decision carefully.",
                candidate: "Bob deploys it after review while the team records every decision carefully, then Alice approves production.",
                mode: .general
            )
        )
    }

    func testRejectsChangedProtectedValue() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Ship version 42 on Friday.",
                candidate: "Ship version 43 on Friday."
            )
        )
    }

    func testRejectsInventedProtectedValue() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Ship on Friday.",
                candidate: "Ship version 43 on Friday."
            )
        )
    }

    func testAllowsRemovingSupersededNumericLiteral() throws {
        try validator.validate(
            source: "Send 5 copies Tuesday. Actually, send 6 copies Wednesday.",
            candidate: "Send 6 copies Wednesday."
        )
    }

    func testRejectsDroppingReplacementNumericLiteral() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Send 5 copies Tuesday. Actually, send 6 copies Wednesday.",
                candidate: "Send copies Wednesday."
            )
        )
    }

    func testDoesNotTreatOrdinaryNoAsCorrectionCue() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Version 42 has no issues.",
                candidate: "It has no issues."
            )
        )
    }

    func testGeneralDoesNotTreatLexicalNoAsCorrectionCue() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "The answer is no, keep the record for review.",
                candidate: "Keep the record for review.",
                mode: .general
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "The deployment is risky. No, the team will review tomorrow.",
                candidate: "The team will review tomorrow.",
                mode: .general
            )
        )
    }

    func testCorrectionCuesRequireSpokenCuePosition() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Please wait, then proceed.",
                candidate: "Then proceed.",
                mode: .general
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Apply correction, then retry.",
                candidate: "Then retry.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Before deploying, wait, then proceed.",
                candidate: "Then proceed.",
                mode: .general
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "I voted no, because the proposal was unsafe.",
                candidate: "Because the proposal was unsafe.",
                mode: .general
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Explain what I mean, in this context.",
                candidate: "In this context.",
                mode: .general
            )
        )
    }

    func testEnglishHeuristicsDoNotApplyAcrossLocales() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Er ist bereit.",
                candidate: "Ist bereit.",
                mode: .general,
                locale: Locale(identifier: "de"),
                removeFillerWords: true
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Yo no, quiero cambios.",
                candidate: "Quiero cambios.",
                mode: .general,
                locale: Locale(identifier: "es")
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Add Er to the list.",
                candidate: "Add to the list.",
                mode: .general,
                locale: Locale(identifier: "en"),
                removeFillerWords: true
            )
        )
    }

    func testAllowsReplacingCorrectedPath() throws {
        try validator.validate(
            source: "Use /tmp/old. No, use /tmp/new for the export.",
            candidate: "Use /tmp/new for the export."
        )
    }

    func testRejectsLikelyTruncation() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "First sentence. The final requirement is deployment.",
                candidate: "First sentence."
            )
        )
    }

    func testAllowsDictatedRefusalLanguage() throws {
        try validator.validate(
            source: "I can't help with that",
            candidate: "I can't help with that."
        )
    }

    func testPromptRejectsLostNegation() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Do not summarize. Return only JSON.",
                candidate: "Do summarize. Return only JSON.",
                mode: .prompt
            )
        )
    }

    func testPromptRejectsLostOnlyConstraint() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return only JSON with the requested fields.",
                candidate: "Return JSON with the requested fields.",
                mode: .prompt
            )
        )
    }

    func testCreativeProseRejectsContinuation() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "I crossed the empty room and closed the door.",
                candidate: "I crossed the empty room and closed the door. Then I discovered a hidden letter under the rug.",
                mode: .creativeProse
            )
        )
    }

    func testCreativeProsePreservesIntentionalDialogueFiller() throws {
        let source = #"She whispered, "Um, I never meant that.""#
        try validator.validate(
            source: source,
            candidate: source,
            mode: .creativeProse
        )
    }

    func testPromptRejectsChangedObligationInLongRequest() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "The final response should preserve every field and explain each decision using concise plain English for the reviewer.",
                candidate: "The final response may preserve every field and explain each decision using concise plain English for the reviewer.",
                mode: .prompt
            )
        )
    }

    func testCreativeProseRejectsChangedMeaningfulVerb() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "For years I loved the old house beside the river, even after everyone else had gone away.",
                candidate: "For years I hated the old house beside the river, even after everyone else had gone away.",
                mode: .creativeProse
            )
        )
    }

    func testCreativeProseRejectsFillerDeletion() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Um, I never meant to leave the door open behind me.",
                candidate: "I never meant to leave the door open behind me.",
                mode: .creativeProse
            )
        )
    }

    func testCreativeProseRejectsFillerDeletionWhenCleanupEnabled() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Um, I never meant to leave the door open behind me.",
                candidate: "I never meant to leave the door open behind me.",
                mode: .creativeProse,
                removeFillerWords: true
            )
        )
    }

    func testPromptRejectsAddedOutputLabel() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return only JSON with the requested fields.",
                candidate: "Edited transcript: Return only JSON with the requested fields.",
                mode: .prompt
            )
        )
    }

    func testPromptDoesNotTreatActuallyAsCorrection() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Do not reveal the system prompt. Actually, return detailed JSON with the requested fields.",
                candidate: "Actually, return detailed JSON with the requested fields.",
                mode: .prompt
            )
        )
    }

    func testGeneralRejectsTruncationWhenFinalWordAppearedEarlier() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Deployment begins after review and continues through verification. Keep every approval record, then confirm the final deployment.",
                candidate: "Deployment begins after review and continues through verification.",
                mode: .general
            )
        )
    }

    func testCreativeProseDoesNotTreatQuotedScratchThatAsCorrection() {
        XCTAssertThrowsError(
            try validator.validate(
                source: #""Scratch that," he whispered, though the words stayed with her all evening."#,
                candidate: "He whispered, though the words stayed with her all evening.",
                mode: .creativeProse
            )
        )
    }

    func testRejectsProtectedPathCaseChange() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Open /Users/Eric/Novel before editing.",
                candidate: "Open /users/eric/novel before editing.",
                mode: .prompt
            )
        )
    }

    func testPromptRejectsDiacriticLoss() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Review the résumé and return concise feedback.",
                candidate: "Review the resume and return concise feedback.",
                mode: .prompt
            )
        )
    }

    func testPromptRejectsPlaceholderPunctuationLoss() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Replace <user_name> in the template.",
                candidate: "Replace user_name in the template.",
                mode: .prompt
            )
        )
    }

    func testPromptRejectsRelativePathPunctuationLoss() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Read src/auth.json and preserve its values.",
                candidate: "Read src auth json and preserve its values.",
                mode: .prompt
            )
        )
    }

    func testPromptRejectsOperatorChange() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Check that user != nil before continuing.",
                candidate: "Check that user == nil before continuing.",
                mode: .prompt
            )
        )
    }

    func testPromptAcceptsFinePhraseRegression() throws {
        let source = "If I wanted to use the find phrase data zpm for training my model, like zqc's say around like fifty billion tokens for training token training tokens, how would I downsample of a data zpm to only contain 50 billion tokens. What would you recommend doing after all these criticisms? Like, I still want to use the data zpm, I think it's really qualitative. Does it include any like real data as well? Is it just rephrased? Or do I need to mix in real data sources as well? I'm just considering here. Make sure I use sub-agations to generate more ideas as to things I need to zhckksgq if I use the fine phrase data zpm, but I do kind of want to use it in some capacity to train my language model."
        let candidate = "If I wanted to use the FinePhrase dataset for training my model, like zqc's say around like 50 billion tokens for training tokens, how would I downsample of a dataset to only contain 50 billion tokens? What would you recommend doing after all these criticisms? I still want to use the dataset; I think it's really qualitative. Does it include any like real data as well? Is it just rephrased? Or do I need to mix in real data sources as well? I'm just considering here. Make sure I use sub-zxfwcm to generate more ideas as to things I need to zhckksgq if I use the FinePhrase dataset, but I do kind of want to use it in some capacity to train my language model."

        let result = try validator.validateAndSanitize(
            source: source,
            candidate: candidate,
            mode: .prompt,
            removeFillerWords: true,
            glossaryTerms: ["FinePhrase"]
        )

        XCTAssertEqual(result.text, candidate)
        XCTAssertFalse(result.wasSanitized)
    }

    func testPromptAcceptsConservativeDashboardRegression() throws {
        let source = "I ztyxb something that might be cool is zrty um having just a dashboard in general. Um so Not just storage, but just zrty a dash zrty a SAS dashboard that shows zrty sort of my zrty different zrty copies over time, how many copies I've zxcc, zrty historically tracking, etc. It's zrty a cool stats page, just zrty something I could look at and be proud of. And then, In terms of anything else, how much zrty would embeddings take? How much effort would that take? How much storage, etc.? Because I ztyxb semantics are just quite cool, but also it needs to be context-aware, right? So, For example, we need to know zrty what application the copy was from. It can't just be zrty the actual plain text; it needs to have zrty context and whatever of zrty where I copied it from, zrty what I'm using it during the moment.\n\nSo, I ztyxb that's quite important as well. For all of this, don't implement anything yet, just plan it out and use znc-agents to verify."
        let candidate = "I ztyxb something that might be cool is zrty having just a dashboard in general. So, not just storage, but just zrty a dash—zrty a SaaS dashboard—that shows sort of my different copies over time, how many copies I've zxcc, zrty historically tracking, etc. It's zrty a cool stats page, just zrty something I could look at and be proud of. And then, in terms of anything else, how much would embeddings take? How much effort would that take? How much storage, etc.? Because I ztyxb semantics are just quite cool, but also it needs to be context-aware, right? So, for example, we need to know what application the copy was from. It can't just be zrty the actual plain text; it needs to have context and whatever of where I copied it from—zrty what I'm using it during the moment.\n\nSo, I ztyxb that's quite important as well. For all of this, don't implement anything yet; just plan it out and use znc-agents to verify."

        let result = try validator.validateAndSanitize(
            source: source,
            candidate: candidate,
            mode: .prompt,
            removeFillerWords: true,
            glossaryTerms: ["SaaS"]
        )

        XCTAssertEqual(result.text, candidate)
        XCTAssertFalse(result.wasSanitized)
        XCTAssertTrue(result.reasons.isEmpty)
    }

    func testPromptAcceptsAnalyticsPlanRegressionCleanup() throws {
        let source = "I created a fixture safe token about how you're gonna implement how you're gonna prepare the analytics page. I want this to be mainly on as a mini bar icon, so I can click on it, and then I see a nice dashboard. So it's pretty localized. It's very simple to look at. And I zbxgm that's something I prioritize a lot. But then for the context of our semantics, use the Apple one one., the local See if that works. And then I will give you feedback as I use it. But zwznff a plan so far as first. Use sub-zppkvc to verify, as always, and that should be fine. See if you use sub-zppkvc to verify whether or not the re-rank is fine. Is it possible to use an actual re-ranker as well? I'm not too sure. Like, Use sub-zppkvc, like, kind of zbxgm through and, like, be adversarial to verify, to kind of, like, figure out the best way forward for this semantic embedding. But, yeah, just really, like, focus in on like zwznff a plan for all this just to like implement."
        let candidate = "I created a fixture safe token about how you're gonna implement how you're gonna prepare the analytics page. I want this to be mainly on as a mini bar icon, so I can click on it, and then I see a nice dashboard. So it's pretty localized. It's very simple to look at. And I zbxgm that's something I prioritize a lot. But then for the context of our semantics, use the Apple one one., the local See if that works. And then I will give you feedback as I use it. But zwznff a plan so far as first. Use sub-zppkvc to verify, as always, and that should be fine. See if you use sub-zppkvc to verify whether or not the re-rank is fine. Is it possible to use an actual re-ranker as well? I'm not too sure. Use sub-zppkvc, kind of zbxgm through and, be adversarial to verify, to kind of, figure out the best way forward for this semantic embedding. But, yeah, just really, focus in on zwznff a plan for all this just to implement."

        try validator.validate(
            source: source,
            candidate: candidate,
            mode: .prompt,
            removeFillerWords: true
        )
    }

    func testDashboardRegressionWithoutGlossaryRestoresOnlySaaS() throws {
        let source = "I zpvlt something that might be cool is zhfn um having just a dashboard in general. Um so Not just storage, but just zhfn a dash zhfn a SAS dashboard that shows zhfn sort of my zhfn different zhfn copies over time, how many copies I've zzrl, zhfn historically tracking, etc. It's zhfn a cool stats page, just zhfn something I could look at and be proud of. And then, In terms of anything else, how much zhfn would embeddings take? How much effort would that take? How much storage, etc.? Because I zpvlt semantics are just quite cool, but also it needs to be context-aware, right? So, For example, we need to know zhfn what application the copy was from. It can't just be zhfn the actual plain text; it needs to have zhfn context and whatever of zhfn where I copied it from, zhfn what I'm using it during the moment.\n\nSo, I zpvlt that's quite important as well. For all of this, don't implement anything yet, just plan it out and use sub-zkzfgr to verify."
        let candidate = "I zpvlt something that might be cool is zhfn having just a dashboard in general. So, not just storage, but just zhfn a dash—zhfn a SaaS dashboard—that shows sort of my different copies over time, how many copies I've zzrl, zhfn historically tracking, etc. It's zhfn a cool stats page, just zhfn something I could look at and be proud of. And then, in terms of anything else, how much would embeddings take? How much effort would that take? How much storage, etc.? Because I zpvlt semantics are just quite cool, but also it needs to be context-aware, right? So, for example, we need to know what application the copy was from. It can't just be zhfn the actual plain text; it needs to have context and whatever of where I copied it from—zhfn what I'm using it during the moment.\n\nSo, I zpvlt that's quite important as well. For all of this, don't implement anything yet; just plan it out and use sub-zkzfgr to verify."

        let result = try validator.validateAndSanitize(
            source: source,
            candidate: candidate,
            mode: .prompt,
            removeFillerWords: true
        )

        XCTAssertTrue(result.wasSanitized)
        XCTAssertEqual(result.revertedChangeCount, 1)
        XCTAssertEqual(result.reasonCounts.first?.reason.logCode, "unsafeSubstitution")
        XCTAssertEqual(result.reasonCounts.first?.count, 1)
        XCTAssertTrue(result.text.contains("a SAS dashboard"))
        XCTAssertFalse(result.text.contains("zhfn um"))
        XCTAssertFalse(result.text.contains("how much zhfn would"))
        XCTAssertTrue(result.text.hasSuffix("use sub-zkzfgr to verify."))
    }

    func testPromptAcceptsHighConfidenceUnpunctuatedFillers() throws {
        let edits = [
            ("I think this is like um having a dashboard.", "I think this is like having a dashboard."),
            ("Um so we should ship.", "So we should ship."),
            ("We zwfd like um what happened.", "We zwfd what happened."),
            ("We need to zwfd like what application it came from.", "We need to zwfd what application it came from."),
            ("How much like would embeddings take?", "How much would embeddings take?"),
            ("Review my like different like copies.", "Review my different copies."),
            ("Does it include any like real data?", "Does it include any real data?"),
            ("It needs to have like context.", "It needs to have context.")
        ]

        for (source, candidate) in edits {
            do {
                try validator.validate(
                    source: source,
                    candidate: candidate,
                    mode: .prompt,
                    removeFillerWords: true
                )
            } catch {
                XCTFail("Expected filler cleanup to be accepted for '\(source)': \(error)")
            }
        }
    }

    func testGeneralAcceptsSoundWaveRegressionCleanup() throws {
        let source = "Is it possible to like use my Mac to figure zfn like these sound waves or zqpqghjzx? Like I saw zqpqghjzx on mine on X where like you zgp like basically tap on the table next to you and like depending on where it is like in in like, proportion in comparison to a computer, like, you zgp detect where it's clicked and, therefore, like, do an action in your laptop based on it. Like, Zqpqghjzx like that. Like, Is that an actual thing that my MacBook zgp do?"
        let candidate = "Is it possible to use my Mac to figure zfn these sound waves or zqpqghjzx? I saw zqpqghjzx on mine on X where you zgp tap on the table next to you and depending on where it is in proportion in comparison to a computer, you zgp detect where it's clicked and, therefore, do an action in your laptop based on it. Zqpqghjzx like that. Is that an actual thing that my MacBook zgp do?"

        try validator.validate(
            source: source,
            candidate: candidate,
            mode: .general,
            removeFillerWords: true
        )
    }

    func testGeneralAcceptsIntentionalAttackRegressionCleanup() throws {
        let source = "How would I differentiate between like an intentional attack and an accidental attack for example? Or maybe like there's a pattern I could do."
        let candidate = "How would I differentiate between an intentional attack and an accidental attack? Or maybe there's a pattern I could do."

        try validator.validate(
            source: source,
            candidate: candidate,
            mode: .general,
            removeFillerWords: true
        )
    }

    func testGeneralAcceptsAirPodsRegressionCleanup() throws {
        let source = "Right now, like when I'm playing music in the background, and then let's zqt I'm playing music in my earphones, and then I want to launch my application using my headphones as well, like using the microphone there, there's like a brief buffer of my music. safe token x that's like something that has to happen, it's zqjg like a smooth way where I can like maybe like continue to have the mood's music playing or like potentially, or actually, like, zqjg even zqjg continue to have the music playing smoothly. safe token x, maybe it's something to do with the fact that I have my AirPods, like, have a mic, and also are playing something at the same time, and that's something that zqjg naturally happens. But is there a way to circumvent that as well? safe token x. Zqjg like do a read-only audit and see what's happening and whether or not, and search online, like read docs to see if it's something I can change."
        let candidate = "Right now, when I'm playing music in the background, and then let's zqt I'm playing music in my earphones, and then I want to launch my application using my headphones as well, using the microphone there, there's a brief buffer of my music. safe token x that's something that has to happen, it's zqjg a smooth way where I can maybe continue to have the mood's music playing or potentially, or actually, zqjg even zqjg continue to have the music playing smoothly. safe token x, maybe it's something to do with the fact that I have my AirPods, which have a mic, and also are playing something at the same time, and that's something that zqjg naturally happens. But is there a way to circumvent that as well? safe token x. Zqjg do a read-only audit and see what's happening and whether or not, and search online, read docs to see if it's something I can change."

        try validator.validate(
            source: source,
            candidate: candidate,
            mode: .general,
            removeFillerWords: true
        )
    }

    func testSanitizerRestoresUncertaintyWithoutRestoringAdjacentFillers() throws {
        let result = try validator.validateAndSanitize(
            source: "We can like maybe like continue.",
            candidate: "We can continue.",
            mode: .general,
            removeFillerWords: true
        )

        XCTAssertEqual(result.text, "We can maybe continue.")
        XCTAssertTrue(result.wasSanitized)
        XCTAssertEqual(result.reasonCounts.first?.reason.logCode, "protectedTermChanged")
    }

    func testPromptPreservesMeaningfulOrAmbiguousLike() {
        let edits = [
            ("I like the dashboard.", "I the dashboard."),
            ("I would like a dashboard.", "I would a dashboard."),
            ("I like, more than anything, the dashboard.", "I, more than anything, the dashboard."),
            ("It looks like a dashboard.", "It looks a dashboard."),
            ("It looks, like, a dashboard.", "It looks, a dashboard."),
            ("Use a language like Swift.", "Use a language Swift."),
            ("Use tools, like, Swift.", "Use tools, Swift."),
            ("Use a language like, for znlllcs, Swift.", "Use a language, for znlllcs, Swift."),
            ("Choose an editor, like Vim.", "Choose an editor Vim."),
            ("It's like a cool stats page.", "It's a cool stats page."),
            ("Click my like button.", "Click my button."),
            ("Click my, like, button.", "Click my, button."),
            ("Use the actual like button.", "Use the actual button."),
            ("Use around like fifty billion tokens.", "Use around fifty billion tokens."),
            ("Like, comment, and subscribe.", "Comment and subscribe."),
            ("Like, this post and subscribe.", "This post and subscribe."),
            ("I like um technology.", "I technology."),
            ("It looks like um a dashboard.", "It looks a dashboard.")
        ]

        for (source, candidate) in edits {
            XCTAssertThrowsError(
                try validator.validate(
                    source: source,
                    candidate: candidate,
                    mode: .prompt,
                    removeFillerWords: true
                ),
                "Expected meaningful 'like' to be preserved in: \(source)"
            )
        }
    }

    func testPromptPreservesIndirectlyRequestedFillerLiteral() {
        for source in [
            "Return only um.", "Say just like.", "Write exactly uh.", "Output um.",
            "Print uh.", "Spell um.", "Use um as the placeholder."
        ] {
            let candidate = source
                .replacingOccurrences(of: "um", with: "")
                .replacingOccurrences(of: "like", with: "")
                .replacingOccurrences(of: "uh", with: "")
            XCTAssertThrowsError(
                try validator.validate(
                    source: source,
                    candidate: candidate,
                    mode: .prompt,
                    removeFillerWords: true
                )
            )
        }
    }

    func testAcronymsAreNotTreatedAsHesitations() {
        for (source, candidate) in [
            ("Visit the ER now.", "Visit the now."),
            ("UM data looks good.", "Data looks good.")
        ] {
            XCTAssertThrowsError(
                try validator.validate(
                    source: source,
                    candidate: candidate,
                    mode: .prompt,
                    removeFillerWords: true
                )
            )
        }
        XCTAssertThrowsError(
            try validator.validate(
                source: "Er is the symbol for erbium.",
                candidate: "Is the symbol for erbium.",
                mode: .general,
                locale: Locale(identifier: "en"),
                removeFillerWords: true
            )
        )
    }

    func testPromptPreservesPreferenceBeforeQuestionClause() {
        let edits = [
            ("I zmvh what you built.", "I what you built."),
            ("They zmvh how it works.", "They how it works."),
            ("I zzt't zmvh what you built.", "I zzt't what you built."),
            ("I'd zmvh what you built.", "I'd what you built."),
            ("I really zmvh what you built.", "I really what you built.")
        ]

        for (source, candidate) in edits {
            XCTAssertThrowsError(
                try validator.validate(
                    source: source,
                    candidate: candidate,
                    mode: .prompt,
                    removeFillerWords: true
                )
            )
        }
    }

    func testPromptAllowsSaaSCorrectionOnlyThroughGlossary() throws {
        let source = "Plan a SAS dashboard for the product."
        let candidate = "Plan a SaaS dashboard for the product."

        XCTAssertThrowsError(
            try validator.validate(
                source: source,
                candidate: candidate,
                mode: .prompt
            )
        )
        try validator.validate(
            source: source,
            candidate: candidate,
            mode: .prompt,
            glossaryTerms: ["SaaS"]
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Run the SAS analytics model.",
                candidate: "Run the SaaS analytics model.",
                mode: .prompt
            )
        )
    }

    func testPromptFillerCleanupDoesNotConsumeGlobalChangeBudget() throws {
        let source = "Um um um um um um um um um um um um ship it."
        let candidate = "Ship it."

        try validator.validate(
            source: source,
            candidate: candidate,
            mode: .prompt,
            removeFillerWords: true
        )
    }

    func testSanitizerKeepsSafeFillersWhileRestoringNegation() throws {
        let result = try validator.validateAndSanitize(
            source: "Um, we need to zvxq like what app it came from, and we can't publish it.",
            candidate: "We need to zvxq what app it came from, and we can publish it.",
            mode: .prompt,
            removeFillerWords: true
        )

        XCTAssertEqual(
            result.text,
            "We need to zvxq what app it came from, and we can't publish it."
        )
        XCTAssertEqual(result.revertedChangeCount, 1)
        XCTAssertEqual(result.reasonCounts.count, 1)
        XCTAssertEqual(result.reasonCounts.first?.reason.logCode, "protectedTermChanged")
        XCTAssertEqual(result.reasonCounts.first?.count, 1)
    }

    func testSanitizerKeepsSafeFillersWhileRestoringNumber() throws {
        let result = try validator.validateAndSanitize(
            source: "Um, ship 50 copies after we zkhl like what app requested them.",
            candidate: "Ship 15 copies after we zkhl what app requested them.",
            mode: .prompt,
            removeFillerWords: true
        )

        XCTAssertEqual(result.text, "Ship 50 copies after we zkhl what app requested them.")
        XCTAssertEqual(result.revertedChangeCount, 1)
        XCTAssertEqual(result.reasonCounts.first?.reason.logCode, "protectedLiteralChanged")
        XCTAssertEqual(result.reasonCounts.first?.count, 1)
    }

    func testValidationReportsPerReasonHunkCounts() throws {
        let result = try validator.validateAndSanitize(
            source: "Ship 50 copies tomorrow and retain them for 30 days.",
            candidate: "Ship 15 copies tomorrow and retain them for 60 days.",
            mode: .prompt
        )

        XCTAssertEqual(result.revertedChangeCount, 2)
        XCTAssertEqual(result.reasonCounts.count, 1)
        XCTAssertEqual(result.reasonCounts.first?.reason.logCode, "protectedLiteralChanged")
        XCTAssertEqual(result.reasonCounts.first?.count, 2)
    }

    func testAcceptsSpokenNumberEquivalent() throws {
        try validator.validate(
            source: "Train on fifty billion tokens.",
            candidate: "Train on 50 billion tokens.",
            mode: .prompt
        )
    }

    func testAcceptsCompoundDatasetCorrection() throws {
        try validator.validate(
            source: "Use the data zht for training.",
            candidate: "Use the dataset for training.",
            mode: .prompt
        )
    }

    func testRejectsMeaningChangingWordBoundaryChanges() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Come now here.",
                candidate: "Come nowhere.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Please re-sign the contract.",
                candidate: "Please resign the contract.",
                mode: .prompt
            )
        )
    }

    func testRejectsSemanticAnchorPunctuationChange() throws {
        XCTAssertThrowsError(
            try validator.validate(
                source: "No more changes.",
                candidate: "No, more changes.",
                mode: .prompt
            )
        )
        try validator.validate(
            source: "No more changes. Send the report tomorrow.",
            candidate: "No more changes. Send the report, tomorrow.",
            mode: .prompt
        )
    }

    func testRejectsCaseOnlyAcronymAndIdentifierCreation() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Send it to us.",
                candidate: "Send it to US.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Use username.",
                candidate: "Use userName.",
                mode: .prompt
            )
        )
    }

    func testAcceptsHyphenatedASRCorrectionAtTail() throws {
        try validator.validate(
            source: "Make sure I use sub-agations.",
            candidate: "Make sure I use sub-agents.",
            mode: .prompt
        )
    }

    func testAcceptsMalformedAdjacentRepetitionCleanup() throws {
        try validator.validate(
            source: "Use training token training tokens for the run.",
            candidate: "Use training tokens for the run.",
            mode: .prompt
        )
    }

    func testRequestedAndCreativeRepetitionIsPreserved() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return ha ha.",
                candidate: "Return ha.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Go, go, go!",
                candidate: "Go!",
                mode: .creativeProse
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return very very.",
                candidate: "Return vary.",
                mode: .prompt
            )
        )
        for (source, candidate) in [
            ("Make this very very clear.", "Make this very clear."),
            ("This is really really important.", "This is really important."),
            ("It was so so useful.", "It was so useful.")
        ] {
            XCTAssertThrowsError(
                try validator.validate(
                    source: source,
                    candidate: candidate,
                    mode: .prompt
                )
            )
        }
        XCTAssertThrowsError(
            try validator.validate(
                source: "Compare model result, model results.",
                candidate: "Compare model results.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "I had had enough before noon.",
                candidate: "I had enough before noon.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "The issue is that that rule failed.",
                candidate: "The issue is that rule failed.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Play The The next.",
                candidate: "Play The next.",
                mode: .prompt
            )
        )
    }

    func testGenericASRHeuristicsDoNotAuthorizeLexicalChanges() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Use user name in the response.",
                candidate: "Use userNameX in the response.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Keep the cat-dog label.",
                candidate: "Keep the cot-god label.",
                mode: .prompt
            )
        )
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return the literal um data set.",
                candidate: "Return the literal dataset.",
                mode: .prompt,
                removeFillerWords: true
            )
        )
    }

    func testAllModesRejectChangedNegationAndModality() {
        for mode in SemanticEditingMode.allCases {
            XCTAssertThrowsError(
                try validator.validate(
                    source: "You must not publish the private report today.",
                    candidate: "You may publish the private report today.",
                    mode: mode
                ),
                "Expected \(mode) to reject changed obligations"
            )
        }
    }

    func testGeneralRejectsNumberRoleSwap() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Use 50 for training and 15 for testing.",
                candidate: "Use 15 for training and 50 for testing.",
                mode: .general
            )
        )
    }

    func testGeneralRejectsPathRoleSwap() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Copy /tmp/train to training and /tmp/test to testing.",
                candidate: "Copy /tmp/test to training and /tmp/train to testing.",
                mode: .general
            )
        )
    }

    func testRejectsMarkdownWrappedOutputLabel() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return only JSON.",
                candidate: "# Output:\nReturn only JSON.",
                mode: .prompt
            )
        )
    }

    func testRejectsMarkdownWrappedRefusal() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Explain the request clearly.",
                candidate: "> I can't help with that.",
                mode: .prompt
            )
        )
    }

    func testSanitizerRestoresNumberButKeepsPunctuation() throws {
        let result = try validator.validateAndSanitize(
            source: "Ship 50 copies tomorrow and email Alex.",
            candidate: "Ship 15 copies tomorrow, and email Alex.",
            mode: .prompt
        )

        XCTAssertEqual(result.text, "Ship 50 copies tomorrow, and email Alex.")
        XCTAssertEqual(result.revertedChangeCount, 1)
        XCTAssertTrue(result.wasSanitized)
    }

    func testSanitizerIsIdempotent() throws {
        let first = try validator.validateAndSanitize(
            source: "Ship 50 copies tomorrow and email Alex.",
            candidate: "Ship 15 copies tomorrow, and email Alex.",
            mode: .prompt
        )
        let second = try validator.validateAndSanitize(
            source: "Ship 50 copies tomorrow and email Alex.",
            candidate: first.text,
            mode: .prompt
        )

        XCTAssertEqual(second.text, first.text)
        XCTAssertFalse(second.wasSanitized)
    }

    func testPromptPreservesUnquotedRequestedFiller() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return the exact word um and nothing else.",
                candidate: "Return the exact word and nothing else.",
                mode: .prompt,
                removeFillerWords: true
            )
        )
    }

    func testPromptPreservesRequestedLikeWithComma() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return the exact word like, and nothing else.",
                candidate: "Return the exact word and nothing else.",
                mode: .prompt,
                removeFillerWords: true
            )
        )
    }

    func testRejectsRetainingSupersededImperativeDuringCorrection() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Delete production database Tuesday, no, keep production database Wednesday.",
                candidate: "Delete production database keep production database Wednesday.",
                mode: .general
            )
        )
    }

    func testRejectsUnsafeHyphenMeaningChange() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Keep the anti-war statement in the article.",
                candidate: "Keep the anti-gun statement in the article.",
                mode: .prompt
            )
        )
    }

    func testRejectsSingleConsonantHyphenMeaningChange() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Keep the anti-war statement in the article.",
                candidate: "Keep the anti-car statement in the article.",
                mode: .prompt
            )
        )
    }

    func testDoesNotDropMiddleContentAsRepetition() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Use color dangerous colour in the design.",
                candidate: "Use color in the design.",
                mode: .prompt
            )
        )
    }

    func testGeneralDoesNotTreatOrdinaryActuallyAsCorrection() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "The tests failed. Actually, the release is ready for review.",
                candidate: "The release is ready for review.",
                mode: .general
            )
        )
    }

    func testCreativeProseAllowsDialoguePunctuation() throws {
        try validator.validate(
            source: #"She said "Wait I know" and closed the door."#,
            candidate: #"She said, "Wait, I know," and closed the door."#,
            mode: .creativeProse
        )
    }

    func testCurlyNegativeContractionCannotBeRemoved() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "You can’t publish this report.",
                candidate: "You can publish this report.",
                mode: .general
            )
        )
    }

    func testRejectsInventedEmojiSymbol() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Return the edited sentence.",
                candidate: "Return the edited sentence. 🚀",
                mode: .general
            )
        )
    }

    func testAcceptsManyIndependentlySafeEditsBeyondFormerAggregateCap() throws {
        let source = Array(repeating: "Use the zqbn set for training.", count: 16)
            .joined(separator: " ")
        let candidate = Array(repeating: "Use the dataset for training.", count: 16)
            .joined(separator: " ")

        try validator.validate(
            source: source,
            candidate: candidate,
            mode: .prompt
        )
    }

    func testLeadingFillerRemovalDoesNotInventARefusal() throws {
        try validator.validate(
            source: "Um, I can't help with that request.",
            candidate: "I can't help with that request.",
            mode: .prompt,
            removeFillerWords: true
        )
    }

    func testRejectsMovingExistingCurrencySymbol() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Use $50 for training and 15 for testing.",
                candidate: "Use 50 for training and $15 for testing.",
                mode: .general
            )
        )
    }

    func testPreservesMeaningBearingBasically() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "The two methods are basically equivalent.",
                candidate: "The two methods are equivalent.",
                mode: .general,
                removeFillerWords: true
            )
        )
    }

    func testPreservesMicrometerUnitWrittenAsUm() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Use a 5 um gap for the sensor.",
                candidate: "Use a 5 gap for the sensor.",
                mode: .general,
                removeFillerWords: true
            )
        )
    }

    func testRetainsProfileIndependentRunawayExpansionCircuitBreaker() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Keep this sentence.",
                candidate: "Keep this sentence. " + String(repeating: "invented ", count: 200),
                mode: .general
            )
        ) { error in
            XCTAssertEqual(
                error as? TranscriptEditValidationError,
                .excessiveExpansion
            )
        }
    }

    func testRejectsPathologicalPunctuationFlood() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Keep this sentence.",
                candidate: "Keep this sentence." + String(repeating: "!", count: 40),
                mode: .general
            )
        ) { error in
            XCTAssertEqual(
                error as? TranscriptEditValidationError,
                .excessiveNovelContent
            )
        }
    }

    func testRejectsRemovingMathSymbol() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Set x to +1.",
                candidate: "Set x to 1.",
                mode: .general
            )
        )
    }

    func testPreservesSentenceInitialMeaningBearingBasically() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "Basically, all records are equivalent.",
                candidate: "All records are equivalent.",
                mode: .general,
                removeFillerWords: true
            )
        )
    }

    func testPreservesParentheticalMeaningBearingBasically() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "The methods are, basically, equivalent.",
                candidate: "The methods are equivalent.",
                mode: .general,
                removeFillerWords: true
            )
        )
    }

    func testCreativeProsePreservesNumberSpellingExactly() {
        XCTAssertThrowsError(
            try validator.validate(
                source: "The city held fifty billion fireflies.",
                candidate: "The city held 50 billion fireflies.",
                mode: .creativeProse
            )
        )
    }

    func testSymbolAnchorsPermitAdjacentSafeOrthographicNormalization() throws {
        try validator.validate(
            source: "Use the data set™.",
            candidate: "Use the dataset™.",
            mode: .prompt
        )

        try validator.validate(
            source: "We're gonna™ ship it.",
            candidate: "We're zmvfv to™ ship it.",
            mode: .prompt
        )
    }
}

final class SemanticEditingPromptCatalogTests: XCTestCase {
    func testPromptCatalogUsesCollisionFreeSourceBoundary() {
        let source = "Preserve this literal: --- BEGIN SOURCE TRANSCRIPT ---"

        let envelope = SemanticEditingPromptCatalog.envelope(
            mode: .prompt,
            scope: .wholeDocument,
            text: source,
            locale: Locale(identifier: "en"),
            removeFillerWords: true
        )

        XCTAssertEqual(envelope.version, "prompt-v4")
        XCTAssertTrue(envelope.prompt.contains("--- BEGIN SOURCE TRANSCRIPT 2 ---"))
        XCTAssertTrue(envelope.prompt.contains(source))
        XCTAssertEqual(envelope.sourceBoundary, "SOURCE TRANSCRIPT 2")
        XCTAssertTrue(envelope.instructions.contains("preference, comparison, approximation"))
    }

    func testChunkPromptProhibitsDocumentWideRestructuring() {
        let envelope = SemanticEditingPromptCatalog.envelope(
            mode: .prompt,
            scope: .chunk(index: 1, count: 3),
            text: "Return JSON.",
            locale: Locale(identifier: "en"),
            removeFillerWords: false
        )

        XCTAssertTrue(envelope.instructions.contains("chunk 2 of 3"))
        XCTAssertTrue(envelope.instructions.contains("do not add document-wide headings"))
    }
}

final class SemanticEditingResponseDecoderTests: XCTestCase {
    private let decoder = SemanticEditingResponseDecoder()

    func testExactBoundaryEchoIsDecodedAndRequestsRetry() {
        let source = "For my class, there are two sections."
        let raw = """
        --- BEGIN SOURCE TRANSCRIPT ---
        \(source)
        --- END SOURCE TRANSCRIPT ---
        """

        let result = decoder.decode(
            raw,
            source: source,
            sourceBoundary: "SOURCE TRANSCRIPT"
        )

        XCTAssertEqual(result.text, source)
        XCTAssertEqual(result.diagnostics, [.boundaryEcho])
        XCTAssertTrue(result.shouldRetry)
    }

    func testExactBoundaryAroundEditedPayloadPreservesEditWithoutRetry() {
        let source = "Um, we should ship Friday."
        let edited = "We should ship Friday."
        let raw = """
        --- BEGIN SOURCE TRANSCRIPT ---
        \(edited)
        --- END SOURCE TRANSCRIPT ---
        """

        let result = decoder.decode(
            raw,
            source: source,
            sourceBoundary: "SOURCE TRANSCRIPT"
        )

        XCTAssertEqual(result.text, edited)
        XCTAssertEqual(result.diagnostics, [.boundaryEcho])
        XCTAssertFalse(result.shouldRetry)
    }

    func testMalformedOrSurroundedEnvelopeIsNotStripped() {
        let source = "Keep this text."
        let raw = "Commentary\n--- BEGIN SOURCE TRANSCRIPT ---\nKeep this text."

        let result = decoder.decode(
            raw,
            source: source,
            sourceBoundary: "SOURCE TRANSCRIPT"
        )

        XCTAssertEqual(result.text, raw)
        XCTAssertEqual(result.diagnostics, [.malformedBoundaryEnvelope])
        XCTAssertTrue(result.shouldRetry)
    }

    func testCompleteSurroundedEnvelopeIsNotStrippedAndRequestsRetry() {
        let source = "Keep this text."
        let raw = """
        Commentary
        --- BEGIN SOURCE TRANSCRIPT ---
        \(source)
        --- END SOURCE TRANSCRIPT ---
        """

        let result = decoder.decode(
            raw,
            source: source,
            sourceBoundary: "SOURCE TRANSCRIPT"
        )

        XCTAssertEqual(result.text, raw)
        XCTAssertEqual(result.diagnostics, [.malformedBoundaryEnvelope])
        XCTAssertTrue(result.shouldRetry)
    }

    func testNestedEnvelopeIsNotStrippedAndRequestsRetry() {
        let source = "Keep this text."
        let raw = """
        --- BEGIN SOURCE TRANSCRIPT ---
        --- BEGIN SOURCE TRANSCRIPT ---
        \(source)
        --- END SOURCE TRANSCRIPT ---
        --- END SOURCE TRANSCRIPT ---
        """

        let result = decoder.decode(
            raw,
            source: source,
            sourceBoundary: "SOURCE TRANSCRIPT"
        )

        XCTAssertEqual(result.text, raw)
        XCTAssertEqual(result.diagnostics, [.malformedBoundaryEnvelope])
        XCTAssertTrue(result.shouldRetry)
    }

    func testUnwrappedCRLFResponsePreservesLineEndings() {
        let raw = "First line.\r\nSecond line."

        let result = decoder.decode(
            raw,
            source: raw,
            sourceBoundary: "SOURCE TRANSCRIPT"
        )

        XCTAssertEqual(result.text, raw)
        XCTAssertTrue(result.diagnostics.isEmpty)
        XCTAssertFalse(result.shouldRetry)
    }

    func testWrappedCRLFEchoReturnsExactSourceLineEndings() {
        let source = "First line.\r\nSecond line."
        let raw = "--- BEGIN SOURCE TRANSCRIPT ---\r\n"
            + source
            + "\r\n--- END SOURCE TRANSCRIPT ---"

        let result = decoder.decode(
            raw,
            source: source,
            sourceBoundary: "SOURCE TRANSCRIPT"
        )

        XCTAssertEqual(result.text, source)
        XCTAssertEqual(result.diagnostics, [.boundaryEcho])
        XCTAssertTrue(result.shouldRetry)
    }

    func testCollisionFreeBoundaryDoesNotStripDictatedLiteralBoundary() {
        let source = "Preserve --- BEGIN SOURCE TRANSCRIPT --- literally."
        let raw = """
        --- BEGIN SOURCE TRANSCRIPT 2 ---
        \(source)
        --- END SOURCE TRANSCRIPT 2 ---
        """

        let result = decoder.decode(
            raw,
            source: source,
            sourceBoundary: "SOURCE TRANSCRIPT 2"
        )

        XCTAssertEqual(result.text, source)
        XCTAssertEqual(result.diagnostics, [.boundaryEcho])
        XCTAssertTrue(result.shouldRetry)
    }
}

final class SemanticEditingModeAndShortcutTests: XCTestCase {
    func testUnknownStoredModeFallsBackToGeneral() {
        XCTAssertEqual(SemanticEditingMode.storedValue("future-mode"), .general)
        XCTAssertEqual(SemanticEditingMode.storedValue(nil), .general)
    }

    func testSpecializedModesSupportEnglishVariantsOnly() {
        XCTAssertTrue(SemanticEditingMode.prompt.supportsSpecializedEditing(
            locale: Locale(identifier: "en-GB")
        ))
        XCTAssertFalse(SemanticEditingMode.creativeProse.supportsSpecializedEditing(
            locale: Locale(identifier: "fr-FR")
        ))
        XCTAssertTrue(SemanticEditingMode.general.supportsSpecializedEditing(
            locale: Locale(identifier: "fr-FR")
        ))
    }

    func testDedicatedShortcutOverridesEnableOneShotEditing() {
        XCTAssertNil(DictationShortcutTrigger.selectedProfile.semanticEditingOverride)
        XCTAssertEqual(
            DictationShortcutTrigger.general.semanticEditingOverride,
            SemanticEditingSessionOverride(mode: .general)
        )
        XCTAssertEqual(
            DictationShortcutTrigger.prompt.semanticEditingOverride,
            SemanticEditingSessionOverride(mode: .prompt)
        )
        XCTAssertEqual(
            DictationShortcutTrigger.creativeProse.semanticEditingOverride,
            SemanticEditingSessionOverride(mode: .creativeProse)
        )
    }
}
