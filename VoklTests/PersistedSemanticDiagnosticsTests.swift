import XCTest
import GRDB
@testable import Vokl

final class PersistedSemanticDiagnosticsTests: XCTestCase {
    func testSnapshotRecordRoundTripsReplayCompleteUTF16Ledger() throws {
        let source = "😀 Um,\r\nvisit https://example.test/a?x=1 and FinePhrase."
        let snapshot = TranscriptSnapshot(
            source,
            glossaryTerms: ["FinePhrase"]
        )
        let diagnostics = SemanticEditingDiagnostics(
            selectorSemanticOperationIDs: ["selector"],
            verifierSemanticOperationIDs: ["verifier"],
            intersectedSemanticOperationIDs: ["joint"],
            appliedSemanticOperationIDs: ["applied"],
            requestSnapshot: SemanticEditingSnapshotRecord(snapshot: snapshot)
        )

        let decoded = try JSONDecoder().decode(
            SemanticEditingDiagnostics.self,
            from: SemanticEditingDiagnosticsPersistence.encode(diagnostics)
        )
        let persisted = try XCTUnwrap(decoded.requestSnapshot)

        XCTAssertEqual(decoded.schemaVersion, 8)
        XCTAssertEqual(decoded.selectorSemanticOperationIDs, ["selector"])
        XCTAssertEqual(decoded.verifierSemanticOperationIDs, ["verifier"])
        XCTAssertEqual(decoded.intersectedSemanticOperationIDs, ["joint"])
        XCTAssertEqual(decoded.appliedSemanticOperationIDs, ["applied"])
        XCTAssertEqual(persisted.snapshotID, snapshot.id)
        XCTAssertEqual(persisted.identityPipelineVersion, snapshot.identityPipelineVersion)
        XCTAssertEqual(persisted.text, source)
        XCTAssertEqual(persisted.reconstructedText, source)
        XCTAssertTrue(persisted.isReplayComplete)
        XCTAssertEqual(persisted.atoms.count, snapshot.atoms.count)
        XCTAssertEqual(persisted.gaps.count, snapshot.gaps.count)
        XCTAssertEqual(persisted.protectedSpans.count, snapshot.protectedSpans.count)
        XCTAssertEqual(persisted.atoms.first?.utf16Location, 3)
    }

    func testReplayCompletenessRejectsTamperedIdentityAtomsAndProtection() throws {
        let snapshot = TranscriptSnapshot("Visit https://example.test now.")
        let encoded = try JSONEncoder().encode(
            SemanticEditingSnapshotRecord(snapshot: snapshot)
        )
        let original = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )

        func decoded(_ mutate: (inout [String: Any]) -> Void) throws
            -> SemanticEditingSnapshotRecord {
            var object = original
            mutate(&object)
            return try JSONDecoder().decode(
                SemanticEditingSnapshotRecord.self,
                from: JSONSerialization.data(withJSONObject: object)
            )
        }

        let changedIdentity = try decoded {
            $0["snapshotID"] = "transcript-snapshot-sha256-v1:tampered"
        }
        XCTAssertFalse(changedIdentity.isReplayComplete)

        let changedNormalization = try decoded { object in
            var atoms = object["atoms"] as! [[String: Any]]
            atoms[0]["normalized"] = "incorrect-normalization"
            object["atoms"] = atoms
        }
        XCTAssertFalse(changedNormalization.isReplayComplete)

        let changedProtectedLiteral = try decoded { object in
            var spans = object["protectedSpans"] as! [[String: Any]]
            spans[0]["literal"] = "https://different.test"
            object["protectedSpans"] = spans
        }
        XCTAssertFalse(changedProtectedLiteral.isReplayComplete)
    }

    func testAcceptedASRRecordContainsReplayAndOwnershipEvidence() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "deploy reblancing now",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let atom = try XCTUnwrap(preparation.snapshot.atoms.first {
            $0.surface == "reblancing"
        })
        let ownedRange = NSRange(
            location: 0,
            length: (preparation.snapshot.text as NSString).length
        )
        let ownership = ContextualASRProposalOwnership(
            snapshotID: preparation.snapshot.id,
            chunkIndex: 2,
            sourceRange: ownedRange
        )

        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [atom.index],
                    replacementTokens: ["rebalancing"],
                    rationale: "phonetic near-match in context",
                    verifierAccepted: true,
                    ownership: ownership
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: [],
            requiresASROwnership: true
        )
        let record = try XCTUnwrap(result.diagnostics.asrProposalRecords.first)

        XCTAssertTrue(record.accepted)
        XCTAssertNotNil(record.operationID)
        XCTAssertNotNil(record.canonicalEffectID)
        XCTAssertEqual(record.snapshotID, preparation.snapshot.id)
        XCTAssertEqual(record.utf16Location, atom.range.location)
        XCTAssertEqual(record.utf16Length, atom.range.length)
        XCTAssertEqual(record.expectedSource, "reblancing")
        XCTAssertEqual(record.replacement, "rebalancing")
        XCTAssertEqual(record.operationKind, "contextualASRCorrection")
        XCTAssertEqual(record.evidenceCategory, "contextualModelAgreement")
        XCTAssertEqual(record.evidenceRationale, "phonetic near-match in context")
        XCTAssertEqual(record.ownershipSnapshotID, ownership.snapshotID)
        XCTAssertEqual(record.ownershipChunkIndex, 2)
        XCTAssertEqual(record.ownershipUTF16Location, ownedRange.location)
        XCTAssertEqual(record.ownershipUTF16Length, ownedRange.length)
    }

    func testPersistedOperationsAndFormattingGapsReplayExactFinalBytes() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "Um, proceed now",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let application = validator.apply(
            GeneratedSemanticPlan(formattedText: "Proceed now!"),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        var diagnostics = application.diagnostics
        diagnostics.requestSnapshot = SemanticEditingSnapshotRecord(
            snapshot: preparation.snapshot
        )

        let persistedData = try SemanticEditingDiagnosticsPersistence.encode(
            diagnostics
        )
        let persisted = try JSONDecoder().decode(
            SemanticEditingDiagnostics.self,
            from: persistedData
        )

        XCTAssertEqual(application.text, "Proceed now!")
        XCTAssertEqual(persisted.replayedFinalText(), application.text)
        XCTAssertTrue(persisted.formattingGapRecords.contains {
            $0.accepted && $0.proposedGap == "!"
        })
        let hesitation = try XCTUnwrap(
            persisted.appliedOperationRecords.first {
                $0.operationKind == "mandatoryHesitation"
            }
        )
        XCTAssertEqual(hesitation.evidence?.canonical, "um")
    }

    func testReplaySnapshotAcceptsCanonicalProtectedURLAtSentenceBoundary() throws {
        let snapshot = TranscriptSnapshot(
            "Visit https://example.invalid/path."
        )
        let record = SemanticEditingSnapshotRecord(snapshot: snapshot)

        XCTAssertTrue(record.isReplayComplete)
        XCTAssertTrue(record.protectedSpans.contains {
            $0.kind == ProtectedTranscriptSpanKind.url.rawValue
        })
    }

    func testPersistenceNormalizesNonFiniteConfidenceWithoutDroppingRecord() throws {
        let snapshot = TranscriptSnapshot("reblancing")
        let diagnostics = SemanticEditingDiagnostics(
            requestSnapshot: SemanticEditingSnapshotRecord(snapshot: snapshot),
            tokenEvidenceSummary: SemanticEditingTokenEvidenceSummary(
                tokenCount: 1,
                tokensWithAlternatives: 0,
                meanConfidence: .nan
            ),
            asrProposalRecords: [SemanticEditingASRProposalRecord(
                sourceAtomIDs: [0],
                replacementTokens: ["rebalancing"],
                verifierAccepted: true,
                accepted: true,
                decisionCode: "asr.accepted",
                snapshotID: snapshot.id,
                utf16Location: 0,
                utf16Length: 10,
                expectedSource: "reblancing",
                replacement: "rebalancing",
                evidenceConfidence: .infinity
            )]
        )

        let decoded = try JSONDecoder().decode(
            SemanticEditingDiagnostics.self,
            from: SemanticEditingDiagnosticsPersistence.encode(diagnostics)
        )

        XCTAssertEqual(decoded.requestSnapshot?.snapshotID, snapshot.id)
        XCTAssertNil(decoded.tokenEvidenceSummary?.meanConfidence)
        XCTAssertNil(decoded.asrProposalRecords.first?.evidenceConfidence)
        XCTAssertTrue(decoded.rejected.contains {
            $0.code == "diagnostics.nonFiniteConfidence"
        })
    }

    func testLegacyASRRecordDecodesWithoutReplayFields() throws {
        let legacy = Data(#"""
        {
            "sourceAtomIDs":[0],
            "replacementTokens":["rebalancing"],
            "verifierAccepted":true,
            "accepted":false,
            "decisionCode":"asr.verifierRejected"
        }
        """#.utf8)

        let decoded = try JSONDecoder().decode(
            SemanticEditingASRProposalRecord.self,
            from: legacy
        )

        XCTAssertNil(decoded.operationID)
        XCTAssertNil(decoded.snapshotID)
        XCTAssertNil(decoded.utf16Location)
        XCTAssertNil(decoded.expectedSource)
        XCTAssertNil(decoded.ownershipChunkIndex)
    }

    func testLegacyDiagnosticsBackfillsVerifierFieldsFromSelectedSemanticIDs() throws {
        let legacy = Data(#"""
        {
            "schemaVersion":5,
            "selectedSemanticOperationIDs":["legacy-selected"]
        }
        """#.utf8)

        let decoded = try JSONDecoder().decode(
            SemanticEditingDiagnostics.self,
            from: legacy
        )

        XCTAssertEqual(decoded.schemaVersion, 5)
        XCTAssertEqual(decoded.selectorSemanticOperationIDs, ["legacy-selected"])
        XCTAssertEqual(decoded.verifierSemanticOperationIDs, ["legacy-selected"])
        XCTAssertEqual(decoded.intersectedSemanticOperationIDs, ["legacy-selected"])
        XCTAssertEqual(decoded.appliedSemanticOperationIDs, ["legacy-selected"])
    }

    func testOptionalDecisionTracePersistsOnlyPrivacySafeCodesAndAtomHash() throws {
        let atomHash = SourceStableIdentity.rawSHA256(
            "optional-atom-ids-v1:2,3,4"
        )
        let trace = SemanticOptionalDecisionTrace(
            operationID: "optional-effect-1",
            roleCode: "ops.optional.selector.role.causalOrConsequential",
            evidenceCode: "ops.optional.evidence.supported.causalOrderedClauseLink",
            hostTierCode: "ops.optional.hostTier.highRisk",
            retryReasonCode: nil,
            evidenceAtomIDHash: atomHash
        )
        let encoded = try SemanticEditingDiagnosticsPersistence.encode(
            SemanticEditingDiagnostics(optionalDecisionTraces: [trace])
        )
        let decoded = try JSONDecoder().decode(
            SemanticEditingDiagnostics.self,
            from: encoded
        )

        XCTAssertEqual(decoded.optionalDecisionTraces, [trace])
        XCTAssertEqual(decoded.optionalDecisionTraces[0].evidenceAtomIDHash.count, 64)
    }

    @MainActor
    func testRecordingPersistsFullSnapshotWhenDiagnosticsDidNotAttachIt() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let id = UUID()
        try await store.addRecordingSync(Recording(
            id: id,
            timestamp: Date(timeIntervalSince1970: 100),
            fileName: Recording.fileName(for: id),
            transcription: "",
            duration: 1,
            status: .pending,
            progress: 0
        ))
        let snapshot = TranscriptSnapshot("😀 keep https://example.test/a unchanged")
        let processed = ProcessedTranscription(
            engineText: snapshot.text,
            deterministicText: snapshot.text,
            finalText: snapshot.text,
            semanticEditingOutcome: .unchangedClean,
            semanticCandidateText: nil,
            semanticEditingMode: .prompt,
            semanticPromptVersion: SemanticEditingPromptRevision.v5OperationSelector,
            validationReasonCodes: [],
            engineConfidence: nil,
            requestSnapshot: snapshot,
            semanticEditingDiagnostics: SemanticEditingDiagnostics(),
            semanticEngineIdentifier: nil,
            semanticModelIdentifier: nil,
            pipelineVersion: SemanticEditingPipelineVersion.v5
        )

        let committed = try await store.transitionRecording(
            id,
            expectedStatuses: [.pending],
            status: .completed,
            progress: 1,
            transcription: processed.finalText,
            processedTranscription: processed
        )
        let data = try XCTUnwrap(committed.semanticDiagnostics)
        let decoded = try JSONDecoder().decode(
            SemanticEditingDiagnostics.self,
            from: data
        )

        XCTAssertEqual(committed.semanticRequestSnapshot, snapshot.text)
        XCTAssertEqual(decoded.requestSnapshot?.snapshotID, snapshot.id)
        XCTAssertEqual(decoded.requestSnapshot?.reconstructedText, snapshot.text)
        XCTAssertTrue(decoded.requestSnapshot?.isReplayComplete == true)
    }
}
