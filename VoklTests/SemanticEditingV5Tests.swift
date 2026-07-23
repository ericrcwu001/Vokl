import XCTest
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import Vokl

private actor ScriptedV5SemanticService: SemanticEditingService {
    enum Behavior: Sendable {
        case selectFirstOptional(formatted: String)
        case deadlineFinalized(formatted: String)
        case unownedVerifiedASR
        case emptyPlan
        case fail
    }

    let behavior: Behavior
    private(set) var capturedRequest: SemanticEditingRequest?

    init(_ behavior: Behavior) {
        self.behavior = behavior
    }

    func availability(for locale: Locale) async -> SemanticEditingAvailability {
        .available
    }

    func edit(_ request: SemanticEditingRequest) async throws -> SemanticEditingResponse {
        capturedRequest = request
        switch behavior {
        case .selectFirstOptional(let formatted):
            return SemanticEditingResponse(
                text: formatted,
                semanticPlan: GeneratedSemanticPlan(
                    selectedOptionalOperationIDs: request.optionalOperations.first.map { [$0.id] } ?? [],
                    selectorOptionalOperationIDs: request.optionalOperations.first.map { [$0.id] } ?? [],
                    verifierOptionalOperationIDs: request.optionalOperations.first.map { [$0.id] } ?? [],
                    formattedText: formatted
                )
            )
        case .deadlineFinalized(let formatted):
            return SemanticEditingResponse(
                text: formatted,
                transportDiagnosticCodes: ["ops.deadlineFinalized"],
                semanticPlan: GeneratedSemanticPlan(
                    selectedOptionalOperationIDs: request.optionalOperations.first.map {
                        [$0.id]
                    } ?? [],
                    selectorOptionalOperationIDs: request.optionalOperations.first.map {
                        [$0.id]
                    } ?? [],
                    verifierOptionalOperationIDs: request.optionalOperations.first.map {
                        [$0.id]
                    } ?? [],
                    formattedText: formatted,
                    chunkOutcomes: [SemanticEditingChunkOutcome(
                        index: 0,
                        attemptCount: 1,
                        acceptedOperationIDs: request.optionalOperations.first.map {
                            [$0.id]
                        } ?? [],
                        diagnosticCodes: ["ops.deadlineFinalized"],
                        usedBaseline: false
                    )]
                )
            )
        case .emptyPlan:
            return SemanticEditingResponse(
                text: request.text,
                semanticPlan: GeneratedSemanticPlan()
            )
        case .unownedVerifiedASR:
            let atomID = request.snapshot.atoms.first {
                $0.normalized == "reblancing"
            }?.index ?? 0
            return SemanticEditingResponse(
                text: request.text,
                semanticPlan: GeneratedSemanticPlan(
                    contextualASRProposals: [ContextualASRProposal(
                        sourceAtomIDs: [atomID],
                        replacementTokens: ["rebalancing"],
                        verifierAccepted: true
                    )]
                )
            )
        case .fail:
            throw SemanticEditingError.timedOut
        }
    }
}

private actor NonCooperativeEditingProbe {
    private var continuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var didStart = false
    private(set) var didTerminate = false

    func suspendIgnoringCancellation() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            didStart = true
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }

    func markTerminated() {
        didTerminate = true
    }
}

private actor EditingEntryProbe {
    private(set) var didEnter = false

    func markEntered() {
        didEnter = true
    }
}

final class SemanticEditingV5Tests: XCTestCase {
    @available(macOS 26.0, *)
    func testVerifierFailureDiagnosticsDoNotExposeGenerationContext() {
        let privateContext = LanguageModelSession.GenerationError.Context(
            debugDescription: "sensitive source must not be persisted"
        )
        XCTAssertEqual(
            AppleSemanticEditingService.verifierFailureDecisionCode(
                LanguageModelSession.GenerationError.rateLimited(privateContext)
            ),
            "asr.verifierUnavailable.rateLimited"
        )
        XCTAssertEqual(
            AppleSemanticEditingService.verifierFailureDecisionCode(
                LanguageModelSession.GenerationError.exceededContextWindowSize(
                    privateContext
                )
            ),
            "asr.verifierUnavailable.contextWindow"
        )
    }

    @available(macOS 26.0, *)
    func testVerifierDecisionsRemainBoundToHostOwnedRepairs() {
        let snapshot = TranscriptSnapshot("run reblancing now")
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(location: 0, length: (snapshot.text as NSString).length)
        )
        let proposal = ContextualASRProposal(
            sourceAtomIDs: [1],
            replacementTokens: ["rebalancing"],
            ownership: ownership
        )

        let accepted = AppleSemanticEditingService.bindVerificationDecision(
            true,
            to: proposal
        )
        XCTAssertEqual(accepted.sourceAtomIDs, proposal.sourceAtomIDs)
        XCTAssertEqual(accepted.replacementTokens, proposal.replacementTokens)
        XCTAssertEqual(accepted.ownership, ownership)
        XCTAssertEqual(accepted.verifierAccepted, true)

        let rejected = AppleSemanticEditingService.bindVerificationDecision(
            false,
            to: proposal,
            decisionCode: "asr.verifierUnavailable.decoding"
        )
        XCTAssertEqual(rejected.sourceAtomIDs, proposal.sourceAtomIDs)
        XCTAssertEqual(rejected.replacementTokens, proposal.replacementTokens)
        XCTAssertEqual(rejected.ownership, ownership)
        XCTAssertEqual(rejected.verifierAccepted, false)
        XCTAssertEqual(rejected.decisionCode, "asr.verifierUnavailable.decoding")
    }

    @available(macOS 26.0, *)
    func testVerifierBatchCapsCallsAndDeadlineResultsFailClosed() {
        let snapshot = TranscriptSnapshot("alpha beta gamma")
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(location: 0, length: (snapshot.text as NSString).length)
        )
        let proposals = snapshot.atoms.map {
            ContextualASRProposal(
                sourceAtomIDs: [$0.index],
                replacementTokens: ["repair\($0.index)"],
                ownership: ownership
            )
        }

        let batch = AppleSemanticEditingService.boundedVerificationBatch(
            proposals,
            repairBudget: 2
        )
        XCTAssertEqual(batch.attempted.map(\.sourceAtomIDs), [[0], [1]])
        XCTAssertEqual(batch.unattempted.map(\.sourceAtomIDs), [[2]])

        let deadline = AppleSemanticEditingService.bindVerificationDecision(
            false,
            to: batch.attempted[1],
            decisionCode: "asr.verifierDeadline"
        )
        XCTAssertFalse(deadline.verifierAccepted)
        XCTAssertEqual(deadline.decisionCode, "asr.verifierDeadline")
        XCTAssertEqual(deadline.ownership, ownership)
    }

    @available(macOS 26.0, *)
    func testVerifierSelectionBindsOnlySuppliedIDsAndOmissionRejects() {
        let snapshot = TranscriptSnapshot("alpha beta")
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(
                location: 0,
                length: (snapshot.text as NSString).length
            )
        )
        let proposals = snapshot.atoms.map {
            ContextualASRProposal(
                sourceAtomIDs: [$0.index],
                replacementTokens: ["repair\($0.index)"],
                ownership: ownership
            )
        }

        let valid = AppleSemanticEditingService.bindVerificationSelection(
            ["repair-A"],
            to: proposals
        )
        XCTAssertTrue(valid[0].verifierAccepted)
        XCTAssertFalse(valid[1].verifierAccepted)
        XCTAssertEqual(valid[1].decisionCode, "asr.verifierRejected")

        let omitted = AppleSemanticEditingService.bindVerificationSelection(
            [],
            to: proposals
        )
        XCTAssertTrue(omitted.allSatisfy { !$0.verifierAccepted })
        XCTAssertTrue(omitted.allSatisfy {
            $0.decisionCode == "asr.verifierRejected"
        })

        let reordered = AppleSemanticEditingService.bindVerificationSelection(
            ["repair-B", "repair-A"],
            to: proposals
        )
        XCTAssertTrue(reordered.allSatisfy { $0.verifierAccepted })
        XCTAssertEqual(
            proposals.indices.map(AppleSemanticEditingService.verificationProposalID),
            ["repair-A", "repair-B"]
        )
        XCTAssertEqual(
            (0..<12).map(AppleSemanticEditingService.verificationProposalID),
            [
                "repair-A", "repair-B", "repair-C", "repair-D",
                "repair-E", "repair-F", "repair-G", "repair-H",
                "repair-I", "repair-J", "repair-K", "repair-L",
            ]
        )
        XCTAssertTrue(
            AppleSemanticEditingService.isValidVerificationSelection(
                [],
                proposalCount: 2
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.isValidVerificationSelection(
                ["repair-B"],
                proposalCount: 2
            )
        )
    }

    @available(macOS 26.0, *)
    func testVerifierSelectionFailsClosedOnUnknownOrDuplicateIDs() {
        let snapshot = TranscriptSnapshot("alpha beta")
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(
                location: 0,
                length: (snapshot.text as NSString).length
            )
        )
        let proposals = snapshot.atoms.map {
            ContextualASRProposal(
                sourceAtomIDs: [$0.index],
                replacementTokens: ["repair\($0.index)"],
                ownership: ownership
            )
        }

        for malformed in [
            ["repair-C"],
            ["repair-A", "repair-A"],
            ["repair-A", "unknown"],
            ["4"],
            ["R0"],
            ["repair-a"],
            [" repair-A"],
            [""],
        ] {
            let rejected = AppleSemanticEditingService
                .bindVerificationSelection(malformed, to: proposals)
            XCTAssertTrue(rejected.allSatisfy { !$0.verifierAccepted })
            XCTAssertTrue(rejected.allSatisfy {
                $0.decisionCode == "asr.verifierMalformedSelection"
            })
        }

        let oversizedSnapshot = TranscriptSnapshot(
            "a b c d e f g h i j k l m"
        )
        let oversizedOwnership = ContextualASRProposalOwnership(
            snapshotID: oversizedSnapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(
                location: 0,
                length: (oversizedSnapshot.text as NSString).length
            )
        )
        let oversized = oversizedSnapshot.atoms.map {
            ContextualASRProposal(
                sourceAtomIDs: [$0.index],
                replacementTokens: ["repair\($0.index)"],
                ownership: oversizedOwnership
            )
        }
        XCTAssertEqual(oversized.count, 13)
        let oversizedRejected = AppleSemanticEditingService
            .bindVerificationSelection(["repair-A"], to: oversized)
        XCTAssertTrue(oversizedRejected.allSatisfy { !$0.verifierAccepted })
        XCTAssertTrue(oversizedRejected.allSatisfy {
            $0.decisionCode == "asr.verifierMalformedSelection"
        })
        XCTAssertFalse(
            AppleSemanticEditingService.isValidVerificationSelection(
                ["repair-A"],
                proposalCount: 13
            )
        )
    }

    @available(macOS 26.0, *)
    func testVerifierRetryPolicyIsBoundedFailClosedAndHostOwned() {
        XCTAssertTrue(
            AppleSemanticEditingService.shouldRetryASRVerification(
                after: "asr.verifierUnavailable.decoding",
                deadlineAllowsRetry: true
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.shouldRetryASRVerification(
                after: "asr.verifierMalformedSelection",
                deadlineAllowsRetry: true
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldRetryASRVerification(
                after: "asr.verifierUnavailable.decoding",
                deadlineAllowsRetry: false
            )
        )
        for nonRetryable in [
            "asr.verifierRejected",
            "asr.verifierUnavailable.guardrail",
            "asr.verifierUnavailable.rateLimited",
        ] {
            XCTAssertFalse(
                AppleSemanticEditingService.shouldRetryASRVerification(
                    after: nonRetryable,
                    deadlineAllowsRetry: true
                )
            )
        }

        let snapshot = TranscriptSnapshot("run reblancing now")
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(
                location: 0,
                length: (snapshot.text as NSString).length
            )
        )
        let proposal = ContextualASRProposal(
            sourceAtomIDs: [1],
            replacementTokens: ["rebalancing"],
            rationale: "bounded host hint",
            verifierAccepted: true,
            ownership: ownership
        )
        let retried = AppleSemanticEditingService.markVerificationRetry([proposal])
        XCTAssertEqual(retried.count, 1)
        XCTAssertEqual(retried[0].sourceAtomIDs, proposal.sourceAtomIDs)
        XCTAssertEqual(retried[0].replacementTokens, proposal.replacementTokens)
        XCTAssertEqual(retried[0].rationale, proposal.rationale)
        XCTAssertEqual(retried[0].ownership, ownership)
        XCTAssertTrue(retried[0].verifierAccepted)
        XCTAssertEqual(
            retried[0].decisionCode,
            "asr.verifierAcceptedAfterRetry"
        )

        let privateContext = LanguageModelSession.GenerationError.Context(
            debugDescription: "must not enter diagnostics"
        )
        XCTAssertEqual(
            AppleSemanticEditingService.verifierRetryFailureDecisionCode(
                LanguageModelSession.GenerationError.decodingFailure(privateContext)
            ),
            "asr.verifierRetryUnavailable.decoding"
        )
        XCTAssertEqual(
            AppleSemanticEditingService.verifierRetrySkippedDeadlineDecisionCode(
                after: "asr.verifierMalformedSelection"
            ),
            "asr.verifierRetrySkippedDeadline.malformedSelection"
        )

        XCTAssertEqual(
            AppleSemanticEditingService.parseASRVerificationRecoverySelection(
                "NONE\n",
                proposalCount: 2
            ),
            []
        )
        XCTAssertEqual(
            AppleSemanticEditingService.parseASRVerificationRecoverySelection(
                "repair-A,repair-B",
                proposalCount: 2
            ),
            ["repair-A", "repair-B"]
        )
        XCTAssertEqual(
            AppleSemanticEditingService.parseASRVerificationRecoverySelection(
                #"["repair-A","repair-B"]"#,
                proposalCount: 2
            ),
            ["repair-A", "repair-B"]
        )
        XCTAssertEqual(
            AppleSemanticEditingService.parseASRVerificationRecoverySelection(
                #"{"acceptedProposalIDs":["repair-A"]}"#,
                proposalCount: 2
            ),
            ["repair-A"]
        )
        XCTAssertEqual(
            AppleSemanticEditingService.parseASRVerificationRecoverySelection(
                #""repair-A""#,
                proposalCount: 2
            ),
            ["repair-A"]
        )
        for malformed in [
            "",
            "repair-A, repair-B",
            "repair-a",
            "R0",
            "acceptedProposalIDs: repair-A",
            "`repair-A`",
            "repair-A,repair-A",
            "repair-C",
            #"{"acceptedProposalIDs":["repair-A"],"reason":"extra"}"#,
            #"{"selected":["repair-A"]}"#,
            #"["repair-A",4]"#,
            #"{"acceptedProposalIDs":["repair-A","repair-A"]}"#,
        ] {
            XCTAssertNil(
                AppleSemanticEditingService.parseASRVerificationRecoverySelection(
                    malformed,
                    proposalCount: 2
                )
            )
        }
    }

    @available(macOS 26.0, *)
    func testOptionalDecisionRetriesOnlyRecoverableOutcomes() {
        for phase in [
            AppleSemanticEditingService.OptionalDecisionPhase.selector,
            .verifier,
        ] {
            let prefix = phase == .selector
                ? "ops.optional.selector."
                : "ops.optional.verifier."
            XCTAssertTrue(
                AppleSemanticEditingService.isRetryableOptionalDecisionReason(
                    prefix + "missingDecision",
                    phase: phase
                )
            )
            for reason in [
                "invalidEvidence.rangeOrder",
                "invalidEvidence.rangeWidth",
                "invalidEvidence.missingCandidateAnchor",
                "invalidEvidence.distantContext",
                "invalidEvidence.ownership",
            ] {
                XCTAssertTrue(
                    AppleSemanticEditingService
                        .isRetryableOptionalDecisionReason(
                            prefix + reason,
                            phase: phase
                        )
                )
            }
            for reason in [
                "unknownID",
                "duplicateID",
                "unavailable.decoding",
            ] {
                XCTAssertFalse(
                    AppleSemanticEditingService
                        .isRetryableOptionalDecisionReason(
                            prefix + reason,
                            phase: phase
                    )
                )
            }
            let uncertainReason = phase == .selector
                ? prefix + "role.semantic.uncertain"
                : prefix + "veto.uncertain"
            XCTAssertTrue(
                AppleSemanticEditingService.isRetryableOptionalDecisionReason(
                    uncertainReason,
                    phase: phase
                )
            )
            XCTAssertEqual(
                AppleSemanticEditingService.optionalDecisionRetryDiagnostic(
                    reasons: [uncertainReason],
                    phase: phase
                ),
                prefix + "retry.uncertain"
            )
            XCTAssertEqual(
                AppleSemanticEditingService.optionalDecisionRetryDiagnostic(
                    reasons: [prefix + "missingDecision"],
                    phase: phase
                ),
                prefix + "retry.missingDecision"
            )
            XCTAssertEqual(
                AppleSemanticEditingService.optionalDecisionRetryDiagnostic(
                    reasons: [prefix + "invalidEvidence.rangeOrder"],
                    phase: phase
                ),
                prefix + "retry.invalidEvidence"
            )
            XCTAssertTrue(
                AppleSemanticEditingService.isRetryableOptionalDecisionReason(
                    prefix + "evidence.unsupported.causalCandidate",
                    phase: phase
                )
            )
            XCTAssertTrue(
                AppleSemanticEditingService.isRetryableOptionalDecisionReason(
                    prefix + "evidence.unsupported.causalClauseOrder",
                    phase: phase
                )
            )
            XCTAssertTrue(
                AppleSemanticEditingService.isRetryableOptionalDecisionReason(
                    prefix + "evidence.ambiguous.modelUncertain",
                    phase: phase
                )
            )
            for evidenceReason in [
                "evidence.ambiguous.causalLinkSyntax",
                "evidence.unsupported.uncertaintyCandidate",
            ] {
                XCTAssertFalse(
                    AppleSemanticEditingService.isRetryableOptionalDecisionReason(
                        prefix + evidenceReason,
                        phase: phase
                    )
                )
            }
        }

        let firstRejections = [
            SemanticOptionalVerificationRejection(
                operationID: "retry-uncertain",
                reasonCode: "ops.optional.selector.role.semantic.uncertain",
                chunkIndex: 0
            ),
            SemanticOptionalVerificationRejection(
                operationID: "keep-causal",
                reasonCode: "ops.optional.selector.role.semantic.causalOrConsequential",
                chunkIndex: 0
            ),
            SemanticOptionalVerificationRejection(
                operationID: "retry-anchor",
                reasonCode: "ops.optional.selector.invalidEvidence.missingCandidateAnchor",
                chunkIndex: 0
            ),
        ]
        let retryAnchorRejection = SemanticOptionalVerificationRejection(
            operationID: "retry-anchor",
            reasonCode: "ops.optional.selector.role.semantic.uncertain",
            chunkIndex: 0
        )
        let merged = AppleSemanticEditingService.mergeOptionalDecisionRetry(
            candidateIDs: [
                "first-valid", "retry-uncertain", "keep-causal",
                "retry-anchor",
            ],
            firstAcceptedIDs: ["first-valid"],
            firstRejections: firstRejections,
            retryAcceptedIDs: ["retry-uncertain"],
            retryRejections: [retryAnchorRejection],
            retryIDs: ["retry-uncertain", "retry-anchor"],
            phase: .selector
        )
        XCTAssertEqual(
            merged.acceptedIDs,
            ["first-valid", "retry-uncertain"]
        )
        XCTAssertEqual(
            merged.rejections.map(\.operationID),
            ["keep-causal", "retry-anchor"]
        )
        XCTAssertEqual(
            merged.rejections.last?.reasonCode,
            "ops.optional.selector.role.semantic.uncertain"
        )
    }

    @available(macOS 26.0, *)
    func testOptionalClassificationCoversTwentyEightCandidatesInSixItemBatches() {
        let candidateIDs = (0..<28).map { "candidate-\($0)" }
        let batches = AppleSemanticEditingService.optionalCandidateBatches(
            candidateIDs
        )

        XCTAssertEqual(batches.map(\.count), [6, 6, 6, 6, 4])
        XCTAssertEqual(batches.flatMap { $0 }, candidateIDs)
        XCTAssertEqual(Set(batches.flatMap { $0 }).count, 28)

        let recovery = AppleSemanticEditingService.optionalRecoveryBatches(
            Array(candidateIDs.prefix(6))
        )
        XCTAssertEqual(recovery.map(\.count), [6])
        XCTAssertEqual(recovery.flatMap { $0 }, Array(candidateIDs.prefix(6)))
        XCTAssertEqual(
            AppleSemanticEditingService.optionalRecoveryBatches(candidateIDs)
                .flatMap { $0 },
            Array(candidateIDs.prefix(6))
        )
    }

    @available(macOS 26.0, *)
    func testOptionalRecoveryPoolsAllFirstPassFailuresOnceAndPreservesOverflow() {
        let candidateIDs = (0..<9).map { "candidate-\($0)" }
        let selectorPrefix = "ops.optional.selector."
        let rejections = candidateIDs.enumerated().map { index, id in
            SemanticOptionalVerificationRejection(
                operationID: id,
                reasonCode: index.isMultiple(of: 2)
                    ? selectorPrefix
                        + "evidence.unsupported.causalCandidate"
                    : selectorPrefix
                        + "evidence.unsupported.causalClauseOrder",
                chunkIndex: 0
            )
        } + [
            SemanticOptionalVerificationRejection(
                operationID: candidateIDs[0],
                reasonCode: selectorPrefix + "missingDecision",
                chunkIndex: 0
            ),
        ]
        let pool = AppleSemanticEditingService.optionalRecoveryPool(
            candidateIDs: candidateIDs,
            rejections: rejections,
            phase: .selector
        )

        XCTAssertEqual(pool.requestedIDs, Array(candidateIDs.prefix(6)))
        XCTAssertEqual(pool.overflowIDs, Array(candidateIDs.dropFirst(6)))
        XCTAssertEqual(pool.firstReasonCodesByID.count, 6)
        XCTAssertEqual(
            pool.firstReasonCodesByID[candidateIDs[0]],
            selectorPrefix + "evidence.unsupported.causalCandidate"
        )
    }

    @available(macOS 26.0, *)
    func testRecoveryPoolPrioritizesHostCausalContradictionsBeforeOverflow() {
        let ids = (0..<10).map { "candidate-\($0)" }
        let prefix = "ops.optional.selector."
        var rejections = Array(ids.prefix(6)).map {
            SemanticOptionalVerificationRejection(
                operationID: $0,
                reasonCode: prefix + "missingDecision",
                chunkIndex: 0
            )
        }
        rejections.append(contentsOf: [
            SemanticOptionalVerificationRejection(
                operationID: ids[6],
                reasonCode: prefix
                    + "evidence.unsupported.causalCandidate",
                chunkIndex: 0
            ),
            SemanticOptionalVerificationRejection(
                operationID: ids[7],
                reasonCode: prefix
                    + "evidence.unsupported.causalClauseOrder",
                chunkIndex: 0
            ),
            SemanticOptionalVerificationRejection(
                operationID: ids[8],
                reasonCode: prefix
                    + "evidence.unsupported.causalCandidate",
                chunkIndex: 0
            ),
            SemanticOptionalVerificationRejection(
                operationID: ids[9],
                reasonCode: prefix + "role.semantic.uncertain",
                chunkIndex: 0
            ),
        ])
        let pool = AppleSemanticEditingService.optionalRecoveryPool(
            candidateIDs: ids,
            rejections: rejections,
            phase: .selector,
            hostTierCodesByID: [
                ids[6]: "ops.optional.hostTier.strongScaffoldPrior",
                ids[7]: "ops.optional.hostTier.strongScaffoldPrior",
                ids[8]: "ops.optional.hostTier.bounded",
            ]
        )

        XCTAssertEqual(
            pool.requestedIDs,
            [ids[6], ids[7], ids[8], ids[0], ids[1], ids[2]]
        )
        XCTAssertEqual(
            pool.overflowIDs,
            [ids[3], ids[4], ids[5], ids[9]]
        )
        XCTAssertEqual(Set(pool.requestedIDs).count, 6)
        XCTAssertEqual(pool.firstReasonCodesByID.count, 6)
    }

    @available(macOS 26.0, *)
    func testNeutralStrongScaffoldRecoveryExcludesAnchorsAndUnsafeClasses() {
        let eligible = "eligible"
        let verifierEligible = "verifier-eligible"
        let missingEligible = "missing-eligible"
        let protected = "protected"
        let bounded = "bounded"
        let ambiguous = "ambiguous"
        let supportedVeto = "supported-veto"
        let causalFailure =
            "ops.optional.selector.evidence.unsupported.causalClauseOrder"
        let pool = AppleSemanticEditingService
            .neutralStrongScaffoldRecoveryPool(
                candidateIDs: [
                    eligible, verifierEligible, missingEligible, protected,
                    bounded, ambiguous, supportedVeto,
                ],
                rejections: [
                    SemanticOptionalVerificationRejection(
                        operationID: eligible,
                        reasonCode: causalFailure,
                        chunkIndex: 0
                    ),
                    SemanticOptionalVerificationRejection(
                        operationID: protected,
                        reasonCode: causalFailure,
                        chunkIndex: 0
                    ),
                    SemanticOptionalVerificationRejection(
                        operationID: bounded,
                        reasonCode: causalFailure,
                        chunkIndex: 0
                    ),
                    SemanticOptionalVerificationRejection(
                        operationID: ambiguous,
                        reasonCode:
                            "ops.optional.selector.evidence.ambiguous.modelUncertain",
                        chunkIndex: 0
                    ),
                    SemanticOptionalVerificationRejection(
                        operationID: verifierEligible,
                        reasonCode:
                            "ops.optional.verifier.evidence.unsupported.causalCandidate",
                        chunkIndex: 0
                    ),
                    SemanticOptionalVerificationRejection(
                        operationID: missingEligible,
                        reasonCode: "ops.optional.verifier.missingDecision",
                        chunkIndex: 0
                    ),
                    SemanticOptionalVerificationRejection(
                        operationID: supportedVeto,
                        reasonCode:
                            "ops.optional.verifier.veto.causalOrConsequential",
                        chunkIndex: 0
                    ),
                    SemanticOptionalVerificationRejection(
                        operationID: supportedVeto,
                        reasonCode: "ops.optional.verifier.missingDecision",
                        chunkIndex: 0
                    ),
                ],
                hostTierCodesByID: [
                    eligible: "ops.optional.hostTier.strongScaffoldPrior",
                    verifierEligible:
                        "ops.optional.hostTier.strongScaffoldPrior",
                    missingEligible:
                        "ops.optional.hostTier.strongScaffoldPrior",
                    protected: "ops.optional.hostTier.strongScaffoldPrior",
                    bounded: "ops.optional.hostTier.bounded",
                    ambiguous: "ops.optional.hostTier.strongScaffoldPrior",
                    supportedVeto:
                        "ops.optional.hostTier.strongScaffoldPrior",
                ],
                protectedCandidateIDs: [protected]
            )

        XCTAssertEqual(
            pool.requestedIDs,
            [eligible, verifierEligible, missingEligible]
        )
        XCTAssertTrue(pool.overflowIDs.isEmpty)
        XCTAssertEqual(
            pool.firstReasonCodesByID[eligible],
            AppleSemanticEditingService.neutralOptionalRecoveryReasonCode
        )
        XCTAssertFalse(
            AppleSemanticEditingService.neutralOptionalRecoveryReasonCode
                .localizedCaseInsensitiveContains("causal")
        )
    }

    @available(macOS 26.0, *)
    func testStructuredRecoveryPlacementRequiresMatchedIsolation() throws {
        func placement(
            _ text: String,
            target: String
        ) throws -> SemanticStructuredRecoveryPlacement? {
            let preparation = SourceFirstSemanticPlanValidator().prepare(
                text: text,
                mode: .prompt,
                locale: Locale(identifier: "en"),
                removeFillerWords: true,
                glossaryTerms: []
            )
            let operation = try XCTUnwrap(
                preparation.optionalOperations.first {
                    $0.expectedSource.caseInsensitiveCompare(target)
                        == .orderedSame
                }
            )
            return AppleSemanticEditingService.structuredRecoveryCandidate(
                operation: operation,
                snapshot: preparation.snapshot,
                sourceRange: NSRange(
                    location: 0,
                    length: (preparation.snapshot.text as NSString).length
                )
            )?.placement
        }

        XCTAssertEqual(
            try placement("So, schedule the review.", target: "So"),
            .opening
        )
        XCTAssertEqual(
            try placement("So schedule the review.", target: "So"),
            .undelimitedOpening
        )
        XCTAssertEqual(
            try placement(
                "We should, basically, schedule the review.",
                target: "basically"
            ),
            .medial
        )
        XCTAssertEqual(
            try placement(
                "We should basically, schedule the review.",
                target: "basically"
            ),
            .rightDelimitedClauseOpening
        )
        XCTAssertEqual(
            try placement("Schedule the review, okay.", target: "okay"),
            .trailing
        )
        XCTAssertNil(
            try placement(
                "We basically need the review.",
                target: "basically"
            )
        )
        XCTAssertNil(
            try placement(
                "We should basically schedule the review.",
                target: "basically"
            )
        )
        XCTAssertNil(
            try placement(
                "We should: basically; schedule the review.",
                target: "basically"
            )
        )
        XCTAssertNil(
            try placement(
                "Schedule the review, okay tomorrow.",
                target: "okay"
            )
        )
        XCTAssertEqual(
            try placement(
                "First.\r\nSo, schedule the review.",
                target: "So"
            ),
            .opening
        )
    }

    @available(macOS 26.0, *)
    func testStructuredRecoveryUsesLocalAliasAndOwnedContext() throws {
        let preparation = SourceFirstSemanticPlanValidator().prepare(
            text: "We should, basically, schedule the review.",
            mode: .prompt,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: []
        )
        let operation = try XCTUnwrap(
            preparation.optionalOperations.first {
                $0.expectedSource.caseInsensitiveCompare("basically")
                    == .orderedSame
            }
        )
        let fullRange = NSRange(
            location: 0,
            length: (preparation.snapshot.text as NSString).length
        )
        let candidate = try XCTUnwrap(
            AppleSemanticEditingService.structuredRecoveryCandidate(
                operationID: "o7",
                operation: operation,
                snapshot: preparation.snapshot,
                sourceRange: fullRange
            )
        )
        XCTAssertEqual(candidate.operationID, "o7")
        XCTAssertTrue(
            Set(candidate.requiredEvidenceAtomIDs).isSubset(
                of: Set(candidate.allowedEvidenceAtomIDs)
            )
        )

        let chunkCutBeforeNextAtom = NSRange(
            location: 0,
            length: NSMaxRange(operation.sourceRange)
        )
        XCTAssertNil(
            AppleSemanticEditingService.structuredRecoveryCandidate(
                operationID: "o7",
                operation: operation,
                snapshot: preparation.snapshot,
                sourceRange: chunkCutBeforeNextAtom
            )
        )
    }

    @available(macOS 26.0, *)
    func testStructuredRecoveryRequiresTwoCompleteAnchoredVotes() {
        let first = SemanticStructuredRecoveryCandidate(
            operationID: "first",
            placement: .opening,
            targetAtomID: 2,
            requiredEvidenceAtomIDs: [2, 3],
            allowedEvidenceAtomIDs: [2, 3],
            priorDecisionFailureCode: nil,
            snapshotSourceSHA256: String(repeating: "a", count: 64),
            expectedSourceSHA256: String(repeating: "b", count: 64),
            bundleSHA256: String(repeating: "c", count: 64)
        )
        let second = SemanticStructuredRecoveryCandidate(
            operationID: "second",
            placement: .medial,
            targetAtomID: 7,
            requiredEvidenceAtomIDs: [6, 7, 8],
            allowedEvidenceAtomIDs: [5, 6, 7, 8, 9],
            priorDecisionFailureCode: nil,
            snapshotSourceSHA256: String(repeating: "a", count: 64),
            expectedSourceSHA256: String(repeating: "d", count: 64),
            bundleSHA256: String(repeating: "e", count: 64)
        )
        let selector = [
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .approve,
                evidenceStartAtomID: 2,
                evidenceEndAtomID: 3
            ),
            SemanticStructuredRecoveryVote(
                operationID: "second",
                role: .approve,
                evidenceStartAtomID: 6,
                evidenceEndAtomID: 8
            ),
        ]
        let verifier = [
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .approve,
                evidenceStartAtomID: 2,
                evidenceEndAtomID: 3
            ),
            SemanticStructuredRecoveryVote(
                operationID: "second",
                role: .preserve,
                evidenceStartAtomID: 6,
                evidenceEndAtomID: 8
            ),
        ]

        let resolution = AppleSemanticEditingService
            .resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: selector,
                verifierVotes: verifier
            )
        XCTAssertEqual(resolution?.selectorApprovedIDs, ["first", "second"])
        XCTAssertEqual(resolution?.verifierApprovedIDs, ["first"])
        XCTAssertEqual(resolution?.appliedIDs, ["first"])

        let missingNeighbor = [
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .approve,
                evidenceStartAtomID: 2,
                evidenceEndAtomID: 2
            ),
            verifier[1],
        ]
        XCTAssertNil(
            AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: missingNeighbor,
                verifierVotes: verifier
            )
        )
        XCTAssertNil(
            AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: [selector[0], selector[0]],
                verifierVotes: verifier
            )
        )

        let outOfPacket = [
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .approve,
                evidenceStartAtomID: 1,
                evidenceEndAtomID: 3
            ),
            selector[1],
        ]
        XCTAssertNil(
            AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: outOfPacket,
                verifierVotes: verifier
            )
        )

        let selectorPreserves = [
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .preserve,
                evidenceStartAtomID: 2,
                evidenceEndAtomID: 3,
                semanticRoleCode: "requestConstraintOrScope"
            ),
            selector[1],
        ]
        let selectorVeto = AppleSemanticEditingService
            .resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: selectorPreserves,
                verifierVotes: [verifier[0], selector[1]]
            )
        XCTAssertEqual(selectorVeto?.appliedIDs, ["second"])

        let bothPreserve = AppleSemanticEditingService
            .resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: [
                    SemanticStructuredRecoveryVote(
                        operationID: "first",
                        role: .preserve,
                        evidenceStartAtomID: 2,
                        evidenceEndAtomID: 3
                    ),
                    SemanticStructuredRecoveryVote(
                        operationID: "second",
                        role: .preserve,
                        evidenceStartAtomID: 6,
                        evidenceEndAtomID: 8
                    ),
                ],
                verifierVotes: [
                    SemanticStructuredRecoveryVote(
                        operationID: "first",
                        role: .preserve,
                        evidenceStartAtomID: 2,
                        evidenceEndAtomID: 3
                    ),
                    SemanticStructuredRecoveryVote(
                        operationID: "second",
                        role: .preserve,
                        evidenceStartAtomID: 6,
                        evidenceEndAtomID: 8
                    ),
                ]
            )
        XCTAssertEqual(bothPreserve?.appliedIDs, [])

        XCTAssertNil(
            AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: [selector[0]],
                verifierVotes: verifier
            )
        )
        XCTAssertNil(
            AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: selector + [SemanticStructuredRecoveryVote(
                    operationID: "unknown",
                    role: .approve,
                    evidenceStartAtomID: 2,
                    evidenceEndAtomID: 3
                )],
                verifierVotes: verifier
            )
        )
        XCTAssertNil(
            AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: selector,
                verifierVotes: [verifier[0], verifier[0]]
            )
        )
        XCTAssertNil(
            AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                candidates: [first, first],
                selectorVotes: selector,
                verifierVotes: verifier
            )
        )
        for invalidVote in [
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .approve,
                evidenceStartAtomID: -1,
                evidenceEndAtomID: 3
            ),
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .approve,
                evidenceStartAtomID: 3,
                evidenceEndAtomID: 2
            ),
            SemanticStructuredRecoveryVote(
                operationID: "first",
                role: .approve,
                evidenceStartAtomID: 0,
                evidenceEndAtomID: 13
            ),
        ] {
            XCTAssertNil(
                AppleSemanticEditingService.resolveStructuredRecoveryVotes(
                    candidates: [first, second],
                    selectorVotes: [invalidVote, selector[1]],
                    verifierVotes: verifier
                )
            )
        }

        let reversed = AppleSemanticEditingService
            .resolveStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: Array(selector.reversed()),
                verifierVotes: Array([verifier[0], selector[1]].reversed())
            )
        XCTAssertEqual(reversed?.appliedIDs, ["first", "second"])

        let candidateLocal = AppleSemanticEditingService
            .resolveCandidateLocalStructuredRecoveryVotes(
                candidates: [first, second],
                selectorVotes: [
                    selector[0],
                    selector[1],
                    selector[1],
                    SemanticStructuredRecoveryVote(
                        operationID: "unknown",
                        role: .approve,
                        evidenceStartAtomID: 2,
                        evidenceEndAtomID: 3
                    ),
                ],
                verifierVotes: [verifier[0], selector[1]]
            )
        XCTAssertEqual(candidateLocal?.selectorApprovedIDs, ["first"])
        XCTAssertEqual(
            candidateLocal?.verifierApprovedIDs,
            ["first", "second"]
        )
        XCTAssertEqual(candidateLocal?.appliedIDs, ["first"])

        let partialValidation = AppleSemanticEditingService
            .validateStructuredRecoveryVotesIndividually(
                [selector[0], selector[1], selector[1]],
                candidates: [first, second]
            )
        XCTAssertEqual(Set(partialValidation.votesByID.keys), ["first"])
        XCTAssertEqual(partialValidation.invalidCandidateIDs, ["second"])
        XCTAssertFalse(partialValidation.hadUnknownVotes)
    }

    @available(macOS 26.0, *)
    func testNeutralBinaryResponsesAreFailClosedAndSourceOrdered() {
        let candidates = ["first", "second", "third"]
        XCTAssertEqual(
            AppleSemanticEditingService.validatedBinaryOptionalIDs(
                candidateIDs: candidates,
                acceptedIDs: ["third", "first"]
            ),
            ["first", "third"]
        )
        XCTAssertEqual(
            AppleSemanticEditingService.validatedBinaryOptionalIDs(
                candidateIDs: candidates,
                acceptedIDs: []
            ),
            []
        )
        XCTAssertNil(
            AppleSemanticEditingService.validatedBinaryOptionalIDs(
                candidateIDs: candidates,
                acceptedIDs: ["unknown"]
            )
        )
        XCTAssertNil(
            AppleSemanticEditingService.validatedBinaryOptionalIDs(
                candidateIDs: candidates,
                acceptedIDs: ["first", "first"]
            )
        )
    }

    @available(macOS 26.0, *)
    func testDuplicateOptionalDecisionsInvalidateOnlySuppliedCandidate() {
        XCTAssertEqual(
            AppleSemanticEditingService
                .duplicatedSuppliedOptionalDecisionIDs(
                    candidateIDs: ["first", "second"],
                    decisionIDs: [
                        "first", "unknown", "first", "unknown", "second",
                    ]
                ),
            ["first"]
        )
        XCTAssertTrue(
            AppleSemanticEditingService
                .duplicatedSuppliedOptionalDecisionIDs(
                    candidateIDs: ["first", "second"],
                    decisionIDs: ["first", "second"]
                ).isEmpty
        )
    }

    @available(macOS 26.0, *)
    func testNeutralBinaryRequiresIndependentAgreementPerCandidate() {
        let candidates = ["joint", "selector-only", "verifier-only"]
        let resolution = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: candidates,
            selectorIDs: ["joint", "selector-only"],
            verifierIDs: ["joint", "verifier-only"]
        )

        XCTAssertEqual(resolution.appliedIDs, ["joint"])
        XCTAssertEqual(resolution.selectorIDs, ["joint", "selector-only"])
        XCTAssertEqual(resolution.verifierIDs, ["joint", "verifier-only"])

        let validPreservation = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: candidates,
            selectorIDs: [],
            verifierIDs: []
        )
        XCTAssertTrue(validPreservation.appliedIDs.isEmpty)
        XCTAssertFalse(
            AppleSemanticEditingService.shouldUseChunkBaseline(
                selectedIDCount: validPreservation.appliedIDs.count,
                hadPacketFallback: false,
                hadInvalidPacket: false
            )
        )
    }

    @available(macOS 26.0, *)
    func testSentenceOpeningSoRetriesOnceButRepeatedSemanticRolePreserves() {
        let reason = "ops.optional.selector.evidence.unsupported.causalCandidate"
        let retryAllowed = AppleSemanticEditingService
            .shouldRetryOptionalDecisionReason(
                reason,
                phase: .selector,
                isSentenceOpeningSo: true
            )
        XCTAssertTrue(retryAllowed)

        let rejection = SemanticOptionalVerificationRejection(
            operationID: "sentence-opening-so",
            reasonCode: reason,
            chunkIndex: 0
        )
        let retryTrace = SemanticOptionalDecisionTrace(
            operationID: "sentence-opening-so",
            roleCode:
                "ops.optional.selector.role.causalOrConsequential",
            evidenceCode:
                "ops.optional.evidence.unsupported.causalClauseOrder",
            hostTierCode:
                "ops.optional.hostTier.strongScaffoldPrior",
            retryReasonCode: reason,
            evidenceAtomIDHash: "atom-hash"
        )
        let directlySafe = AppleSemanticEditingService
            .affirmativelySafeRecoveryIDs(
                candidateIDs: ["sentence-opening-so"],
                acceptedIDs: ["sentence-opening-so"],
                traces: [retryTrace],
                phase: .selector
            )
        XCTAssertEqual(directlySafe, [])
        let semanticPreserve = SemanticOptionalVerificationRejection(
            operationID: "sentence-opening-so",
            reasonCode: "ops.optional.selector.retry.semanticPreserve",
            chunkIndex: 0
        )
        let merged = AppleSemanticEditingService.mergeOptionalDecisionRetry(
            candidateIDs: ["sentence-opening-so"],
            firstAcceptedIDs: [],
            firstRejections: [rejection],
            retryAcceptedIDs: directlySafe,
            retryRejections: [semanticPreserve],
            retryIDs: ["sentence-opening-so"],
            phase: .selector
        )
        XCTAssertEqual(merged.acceptedIDs, [])
        XCTAssertEqual(merged.rejections, [semanticPreserve])
    }

    @available(macOS 26.0, *)
    func testVerifierRecoveryPoolIsIndependentAndRequiresDirectNoVeto() {
        let ids = (0..<7).map { "verifier-\($0)" }
        let reason = "ops.optional.verifier.evidence.unsupported."
            + "causalClauseOrder"
        let pool = AppleSemanticEditingService.optionalRecoveryPool(
            candidateIDs: ids,
            rejections: ids.map {
                SemanticOptionalVerificationRejection(
                    operationID: $0,
                    reasonCode: reason,
                    chunkIndex: 1
                )
            },
            phase: .verifier,
            hostTierCodesByID: [
                ids[6]: "ops.optional.hostTier.strongScaffoldPrior",
            ]
        )
        XCTAssertEqual(
            pool.requestedIDs,
            [ids[6], ids[0], ids[1], ids[2], ids[3], ids[4]]
        )
        XCTAssertEqual(pool.overflowIDs, [ids[5]])

        let safe = AppleSemanticEditingService.affirmativelySafeRecoveryIDs(
            candidateIDs: [ids[0], ids[1]],
            acceptedIDs: [ids[0], ids[1]],
            traces: [
                SemanticOptionalDecisionTrace(
                    operationID: ids[0],
                    roleCode: "ops.optional.verifier.role.noVeto",
                    evidenceCode: "ops.optional.evidence.notRequired",
                    hostTierCode: "ops.optional.hostTier.bounded",
                    retryReasonCode: reason,
                    evidenceAtomIDHash: "hash-0"
                ),
                SemanticOptionalDecisionTrace(
                    operationID: ids[1],
                    roleCode: "ops.optional.verifier.role.uncertain",
                    evidenceCode:
                        "ops.optional.evidence.ambiguous.modelUncertain",
                    hostTierCode: "ops.optional.hostTier.bounded",
                    retryReasonCode: reason,
                    evidenceAtomIDHash: "hash-1"
                ),
            ],
            phase: .verifier
        )
        XCTAssertEqual(safe, [ids[0]])
    }

    @available(macOS 26.0, *)
    func testOptionalClassificationRoundRobinCoversLaterChunksBeforeDenseTail() {
        let dense = (0..<28).map { "dense-\($0)" }
        let short = (0..<2).map { "short-\($0)" }
        let medium = (0..<8).map { "medium-\($0)" }
        let schedule = AppleSemanticEditingService
            .roundRobinOptionalCandidateBatches([dense, short, medium])

        XCTAssertEqual(
            Array(schedule.prefix(3).map(\.chunkIndex)),
            [0, 1, 2]
        )
        XCTAssertEqual(
            schedule.filter { $0.chunkIndex == 0 }.flatMap(\.candidateIDs),
            dense
        )
        XCTAssertEqual(
            schedule.filter { $0.chunkIndex == 1 }.flatMap(\.candidateIDs),
            short
        )
        XCTAssertEqual(
            schedule.filter { $0.chunkIndex == 2 }.flatMap(\.candidateIDs),
            medium
        )
    }

    @available(macOS 26.0, *)
    func testCompactCandidateLinesDoNotDuplicateLexicalSource() {
        let lexicalSentinel = "lexical-source-sentinel"
        let lines = (0..<28).map { index in
            AppleSemanticEditingService.compactOptionalCandidateLine(
                id: "o\(index + 1)",
                kindCode: "optionalDiscourse",
                targetAtomIDs: [index],
                hostTierCode: "ops.optional.hostTier.bounded",
                evidenceCategory: "parentheticalDiscourse",
                firstReasonCode: index < 6
                    ? "ops.optional.selector.evidence.unsupported."
                        + "causalClauseOrder"
                    : nil
            )
        }
        for line in lines {
            XCTAssertFalse(line.contains(lexicalSentinel))
            XCTAssertFalse(line.contains("source="))
            XCTAssertFalse(line.contains("replacement="))
            XCTAssertFalse(line.contains("localAtoms="))
            XCTAssertTrue(line.contains("targetAtomIDs="))
            XCTAssertTrue(line.contains("hostTier="))
            XCTAssertTrue(line.contains("evidence="))
        }
        XCTAssertTrue(lines[0].contains("firstReason="))
        XCTAssertFalse(lines[6].contains("firstReason="))

        let promptFragment = "0=\(lexicalSentinel)\n"
            + lines.joined(separator: "\n")
        XCTAssertEqual(
            promptFragment.components(separatedBy: lexicalSentinel).count - 1,
            1
        )
        XCTAssertEqual(
            AppleSemanticEditingService.optionalCandidateBatches(
                (0..<28).map { "o\($0 + 1)" }
            ).map(\.count),
            [6, 6, 6, 6, 4]
        )
    }

    @available(macOS 26.0, *)
    func testOptionalPromptIncludesOnlyHostValidatableCandidateNeighborhood() {
        let source = (0..<25).map { "word\($0)" }.joined(separator: " ")
        let snapshot = TranscriptSnapshot(source)
        let target = snapshot.atoms[10]
        let operation = SourceEditOperation(
            transportAliasID: "candidate",
            snapshotID: snapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: target.range,
            expectedSource: target.surface,
            replacement: "",
            evidence: .mechanicallyEligibleDiscourse(term: target.surface),
            atomIndices: [target.index]
        )

        let atomIDs = AppleSemanticEditingService.optionalPromptAtomIDs(
            candidateIDs: ["candidate"],
            operationsByID: ["candidate": operation],
            snapshot: snapshot,
            sourceRange: NSRange(
                location: 0,
                length: (source as NSString).length
            )
        )

        XCTAssertEqual(atomIDs, Array(4...16))
        XCTAssertFalse(atomIDs.contains(3))
        XCTAssertFalse(atomIDs.contains(17))
    }

    @available(macOS 26.0, *)
    func testOptionalSemanticPacketIncludesPriorSentenceTailAndClause() {
        let previous = (0..<15).map { "prior\($0)" }.joined(separator: " ")
        let current = (0..<21).map { "current\($0)" }
            .joined(separator: " ")
        let source = previous + ". So " + current + "."
        let snapshot = TranscriptSnapshot(source)
        let target = snapshot.atoms[15]
        let operation = SourceEditOperation(
            transportAliasID: "candidate",
            snapshotID: snapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: target.range,
            expectedSource: target.surface,
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: target.surface),
            atomIndices: [target.index]
        )

        let atomIDs = AppleSemanticEditingService
            .optionalSemanticPacketAtomIDs(
                candidateIDs: ["candidate"],
                operationsByID: ["candidate": operation],
                snapshot: snapshot,
                sourceRange: NSRange(
                    location: 0,
                    length: (source as NSString).length
                )
            )

        XCTAssertEqual(atomIDs.count, 24)
        XCTAssertEqual(atomIDs.first, 5)
        XCTAssertEqual(atomIDs.last, 28)
        XCTAssertTrue(atomIDs.contains(target.index))
        XCTAssertTrue(atomIDs.contains(target.index + 10))
        XCTAssertFalse(atomIDs.contains(4))
    }

    @available(macOS 26.0, *)
    func testRuntimePromptBudgetUsesClassificationVetoAndASRShapes() {
        let shapes = [
            SemanticRuntimePromptTokenShape(
                instructionTokens: 120,
                promptTokens: 1_500,
                maximumResponseTokens: 288
            ),
            SemanticRuntimePromptTokenShape(
                instructionTokens: 140,
                promptTokens: 1_600,
                maximumResponseTokens: 288
            ),
            SemanticRuntimePromptTokenShape(
                instructionTokens: 110,
                promptTokens: 1_800,
                maximumResponseTokens: 768
            ),
        ]
        XCTAssertEqual(
            AppleSemanticEditingService.boundedRuntimeResponseTokenBudget(
                contextSize: 4_096,
                sourceTokens: 900,
                maximumSourceTokens: 1_024,
                safetyTokens: 410,
                shapes: shapes
            ),
            768
        )
        XCTAssertNil(
            AppleSemanticEditingService.boundedRuntimeResponseTokenBudget(
                contextSize: 3_000,
                sourceTokens: 900,
                maximumSourceTokens: 1_024,
                safetyTokens: 410,
                shapes: shapes
            )
        )
        XCTAssertNil(
            AppleSemanticEditingService.boundedRuntimeResponseTokenBudget(
                contextSize: 4_096,
                sourceTokens: 1_025,
                maximumSourceTokens: 1_024,
                safetyTokens: 410,
                shapes: shapes
            )
        )
    }

    @available(macOS 26.0, *)
    func testDenseOptionalCandidatesDoNotInflateLeanASRPromptOrAggregateBudget() {
        let snapshot = TranscriptSnapshot(
            "alpha beta gamma delta",
            additionalProtectedSpans: [ProtectedTranscriptSpan(
                range: NSRange(location: 6, length: 4),
                literal: "beta",
                kind: .quotation
            )]
        )
        let prompt = AppleSemanticEditingService
            .leanContextualASRProposalPrompt(
                snapshot: snapshot,
                sourceRange: NSRange(
                    location: 0,
                    length: (snapshot.text as NSString).length
                ),
                hostProposals: [],
                glossaryTerms: ["gamma"],
                repairBudget: 2
            )
        let denseCandidateIDs = (0..<28).map { "optional-sentinel-\($0)" }
        XCTAssertFalse(denseCandidateIDs.contains { prompt.contains($0) })
        XCTAssertFalse(prompt.contains("formattedText"))
        XCTAssertFalse(prompt.contains("selectedOperationIDs"))

        let asrShape = SemanticRuntimePromptTokenShape(
            instructionTokens: 100,
            promptTokens: 700,
            maximumResponseTokens: 192
        )
        let selectorShape = SemanticRuntimePromptTokenShape(
            instructionTokens: 100,
            promptTokens: 1_200,
            maximumResponseTokens: 288
        )
        let sparseShapes = [selectorShape, selectorShape, asrShape]
        let denseShapes = Array(repeating: selectorShape, count: 10)
            + [asrShape]
        let sparseBudget = AppleSemanticEditingService
            .boundedRuntimeResponseTokenBudget(
                contextSize: 4_096,
                sourceTokens: 900,
                maximumSourceTokens: 1_024,
                safetyTokens: 410,
                shapes: sparseShapes
            )
        let denseBudget = AppleSemanticEditingService
            .boundedRuntimeResponseTokenBudget(
                contextSize: 4_096,
                sourceTokens: 900,
                maximumSourceTokens: 1_024,
                safetyTokens: 410,
                shapes: denseShapes
            )
        XCTAssertEqual(denseBudget, sparseBudget)
        XCTAssertEqual(denseBudget, 288)
    }

    @available(macOS 26.0, *)
    func testRuntimeDeadlineReserveIsStrictAndFailClosed() {
        XCTAssertTrue(
            AppleSemanticEditingService.shouldStartRuntimeWork(
                remainingMilliseconds: 1_001
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldStartRuntimeWork(
                remainingMilliseconds: 1_000
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldStartRuntimeWork(
                remainingMilliseconds: 999
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.shouldStartPairedOptionalWork(
                remainingMilliseconds: 17_001
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldStartPairedOptionalWork(
                remainingMilliseconds: 17_000
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldStartPairedOptionalWork(
                remainingMilliseconds: 16_999
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldUseChunkBaseline(
                selectedIDCount: 1,
                hadPacketFallback: true,
                hadInvalidPacket: false
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.shouldUseChunkBaseline(
                selectedIDCount: 0,
                hadPacketFallback: true,
                hadInvalidPacket: false
            )
        )
    }

    @available(macOS 26.0, *)
    func testOptionalCausalEvidenceRequiresOrderedClauseBoundedAnchors() {
        let supported = TranscriptSnapshot(
            "The cache failed, so retry the request."
        )
        let supportedResult = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .causalOrConsequential,
                candidateAtomIDs: [3],
                evidenceAtomIDs: [2, 3, 4],
                snapshot: supported
            )
        XCTAssertEqual(supportedResult.support, .supported)
        XCTAssertEqual(
            supportedResult.reasonCode,
            "ops.optional.evidence.supported.causalOrderedClauseLink"
        )

        let unrelatedCue = TranscriptSnapshot(
            "So retry because the cache failed."
        )
        let unrelatedResult = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .causalOrConsequential,
                candidateAtomIDs: [0],
                evidenceAtomIDs: [0, 1, 2, 3],
                snapshot: unrelatedCue
            )
        XCTAssertEqual(unrelatedResult.support, .unsupported)

        let syntacticallyAmbiguous = TranscriptSnapshot(
            "The cache failed so retry the request."
        )
        let ambiguousResult = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .causalOrConsequential,
                candidateAtomIDs: [3],
                evidenceAtomIDs: [2, 3, 4],
                snapshot: syntacticallyAmbiguous
            )
        XCTAssertEqual(ambiguousResult.support, .ambiguous)
        XCTAssertEqual(
            ambiguousResult.reasonCode,
            "ops.optional.evidence.ambiguous.causalLinkSyntax"
        )
    }

    @available(macOS 26.0, *)
    func testOptionalUncertaintyEvidenceIsCandidateBoundAndFailClosed() {
        let marker = TranscriptSnapshot("Maybe retry the request.")
        let supported = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .stanceOrUncertainty,
                candidateAtomIDs: [0],
                evidenceAtomIDs: [0, 1],
                snapshot: marker
            )
        XCTAssertEqual(supported.support, .supported)

        let unrelatedMarker = TranscriptSnapshot(
            "Basically maybe retry the request."
        )
        let unsupported = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .stanceOrUncertainty,
                candidateAtomIDs: [0],
                evidenceAtomIDs: [0, 1, 2],
                snapshot: unrelatedMarker
            )
        XCTAssertEqual(unsupported.support, .unsupported)

        let abstention = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .modelUncertain,
                candidateAtomIDs: [0],
                evidenceAtomIDs: [0, 1],
                snapshot: unrelatedMarker
            )
        XCTAssertEqual(abstention.support, .ambiguous)
        XCTAssertEqual(
            abstention.reasonCode,
            "ops.optional.evidence.ambiguous.modelUncertain"
        )
    }

    @available(macOS 26.0, *)
    func testOptionalEvidenceHashDependsOnlyOnAtomIDs() {
        let first = TranscriptSnapshot("Alpha beta gamma.")
        let second = TranscriptSnapshot("Delta epsilon zeta.")
        let firstResult = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .modelUncertain,
                candidateAtomIDs: [1],
                evidenceAtomIDs: [0, 1, 2],
                snapshot: first
            )
        let secondResult = AppleSemanticEditingService
            .resolveOptionalRoleEvidence(
                claim: .modelUncertain,
                candidateAtomIDs: [1],
                evidenceAtomIDs: [0, 1, 2],
                snapshot: second
            )
        XCTAssertEqual(
            firstResult.evidenceAtomIDHash,
            secondResult.evidenceAtomIDHash
        )
        XCTAssertEqual(firstResult.evidenceAtomIDHash.count, 64)
    }

    @available(macOS 26.0, *)
    func testClassificationFirstASRPassIsProfileBoundedAndChunkOwned() throws {
        XCTAssertTrue(
            AppleSemanticEditingService.shouldRunContextualASRProposalPass(
                mode: .general,
                repairBudget: 2
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.shouldRunContextualASRProposalPass(
                mode: .prompt,
                repairBudget: 1
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldRunContextualASRProposalPass(
                mode: .creativeProse,
                repairBudget: 2
            )
        )
        XCTAssertFalse(
            AppleSemanticEditingService.shouldRunContextualASRProposalPass(
                mode: .general,
                repairBudget: 0
            )
        )

        let snapshot = TranscriptSnapshot("run reblancing now safely")
        let ownedRange = (snapshot.text as NSString).range(of: "reblancing now")
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 0,
            sourceRange: ownedRange
        )
        let valid = AppleSemanticEditingService.validatedGeneratedASRProposal(
            sourceAtomIDs: [1],
            replacementTokens: ["rebalancing"],
            rationale: "sanitized bounded repair",
            ownership: ownership,
            snapshot: snapshot
        )
        XCTAssertEqual(valid.proposal?.sourceAtomIDs, [1])
        XCTAssertEqual(valid.proposal?.replacementTokens, ["rebalancing"])
        XCTAssertEqual(valid.proposal?.ownership, ownership)
        XCTAssertNil(valid.reasonCode)

        let noncontiguous = AppleSemanticEditingService
            .validatedGeneratedASRProposal(
                sourceAtomIDs: [1, 3],
                replacementTokens: ["rebalancing"],
                rationale: "invalid",
                ownership: ownership,
                snapshot: snapshot
            )
        XCTAssertNil(noncontiguous.proposal)
        XCTAssertEqual(noncontiguous.reasonCode, "asr.proposerInvalidShape")

        let outsideChunk = AppleSemanticEditingService
            .validatedGeneratedASRProposal(
                sourceAtomIDs: [3],
                replacementTokens: ["securely"],
                rationale: "invalid",
                ownership: ownership,
                snapshot: snapshot
            )
        XCTAssertNil(outsideChunk.proposal)
        XCTAssertEqual(
            outsideChunk.reasonCode,
            "asr.proposerOutsideOwnedChunk"
        )
    }

    @available(macOS 26.0, *)
    func testOrthographicHostHintRequiresProposerAgreementBeforeVerification() {
        XCTAssertFalse(
            AppleSemanticEditingService.canVerifyHostASRHintDirectly(
                .orthographicSuggestion
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.canVerifyHostASRHintDirectly(
                .explicitContext
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.canVerifyHostASRHintDirectly(
                .glossary
            )
        )
    }

    @available(macOS 26.0, *)
    func testPrimaryGenerationRunsOnlyForHostSuppliedOptionalIDs() {
        XCTAssertFalse(
            AppleSemanticEditingService.requiresPrimaryGeneration(
                allowedOperationIDs: []
            )
        )
        XCTAssertTrue(
            AppleSemanticEditingService.requiresPrimaryGeneration(
                allowedOperationIDs: ["O1"]
            )
        )

        let source = "Host-owned mandatory result."
        let bypass = AppleSemanticEditingService.primaryGenerationBypassAttempt(
            source: source,
            allowedOperationIDs: []
        )
        XCTAssertEqual(bypass?.formattedText, source)
        XCTAssertEqual(bypass?.selectedIDs, [])
        XCTAssertEqual(bypass?.proposals, [])
        XCTAssertEqual(
            bypass?.diagnosticCodes,
            ["ops.selectorSkipped.noOptionalIDs"]
        )
        XCTAssertEqual(bypass?.isValid, true)
        XCTAssertEqual(bypass?.requiresRetry, false)
        XCTAssertNil(
            AppleSemanticEditingService.primaryGenerationBypassAttempt(
                source: source,
                allowedOperationIDs: ["O1"]
            )
        )
    }

    @available(macOS 26.0, *)
    func testVerifierPromptContextIsHashBoundAndLimitedToEightAtomsPerSide() throws {
        let source = (0..<40).map { "word\($0)" }.joined(separator: " ")
        let snapshot = TranscriptSnapshot(source)
        let proposal = ContextualASRProposal(
            sourceAtomIDs: [20],
            replacementTokens: ["repair"]
        )

        let context = try XCTUnwrap(
            AppleSemanticEditingService.boundedVerificationPromptContext(
                for: proposal,
                in: snapshot,
                contextRadius: 100
            )
        )

        XCTAssertEqual(context.snapshotSourceSHA256, snapshot.sourceSHA256)
        XCTAssertEqual(context.sourceAtomIDs, [20])
        XCTAssertEqual(context.exactSource, "word20")
        XCTAssertEqual(context.contextBefore.map(\.id), Array(12...19))
        XCTAssertEqual(context.contextAfter.map(\.id), Array(21...28))
        XCTAssertFalse(context.contextBefore.contains { $0.surface == "word0" })
        XCTAssertFalse(context.contextAfter.contains { $0.surface == "word39" })
    }

    @available(macOS 26.0, *)
    func testVerifierPromptContextHandlesEdgesAndRejectsInvalidBindings() throws {
        let snapshot = TranscriptSnapshot("alpha beta gamma delta")
        let first = try XCTUnwrap(
            AppleSemanticEditingService.boundedVerificationPromptContext(
                for: ContextualASRProposal(
                    sourceAtomIDs: [0],
                    replacementTokens: ["alfa"]
                ),
                in: snapshot
            )
        )
        XCTAssertTrue(first.contextBefore.isEmpty)
        XCTAssertEqual(first.contextAfter.map(\.id), [1, 2, 3])

        let last = try XCTUnwrap(
            AppleSemanticEditingService.boundedVerificationPromptContext(
                for: ContextualASRProposal(
                    sourceAtomIDs: [3],
                    replacementTokens: ["dellta"]
                ),
                in: snapshot,
                contextRadius: -1
            )
        )
        XCTAssertTrue(last.contextBefore.isEmpty)
        XCTAssertTrue(last.contextAfter.isEmpty)

        XCTAssertNil(
            AppleSemanticEditingService.boundedVerificationPromptContext(
                for: ContextualASRProposal(
                    sourceAtomIDs: [0, 2],
                    replacementTokens: ["replacement"]
                ),
                in: snapshot
            )
        )
        XCTAssertNil(
            AppleSemanticEditingService.boundedVerificationPromptContext(
                for: ContextualASRProposal(
                    sourceAtomIDs: [99],
                    replacementTokens: ["replacement"]
                ),
                in: snapshot
            )
        )
    }

    func testMandatoryDerivedCapitalizationIsOmittedWhenAnotherRequiredEditDeletesIt() {
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: "Um, let me frame the request—discard that. Write the final request.",
            mode: .prompt,
            locale: Locale(identifier: "en-US"),
            removeFillerWords: true,
            glossaryTerms: []
        )

        XCTAssertEqual(preparation.baseline.text, "Write the final request.")
        XCTAssertFalse(preparation.mandatoryOperations.contains {
            $0.kind == .capitalization && $0.expectedSource == "let"
        })
        let result = validator.apply(
            GeneratedSemanticPlan(),
            to: preparation,
            mode: .prompt,
            locale: Locale(identifier: "en-US"),
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(result.text, "Write the final request.")
        XCTAssertFalse(result.diagnostics.rejected.map(\.code).contains(
            "ops.overlap"
        ))
    }

    func testASRProposalOwnershipRejectsCrossChunkAndStaleAtomIDs() throws {
        let snapshot = TranscriptSnapshot("First chunk. Second chunk.")
        let secondAtom = try XCTUnwrap(
            snapshot.atoms.first(where: { $0.surface == "Second" })
        )
        let secondRange = NSRange(
            location: secondAtom.range.location,
            length: (snapshot.text as NSString).length - secondAtom.range.location
        )
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 1,
            sourceRange: secondRange
        )

        XCTAssertTrue(ownership.owns(
            sourceAtomIDs: [secondAtom.index],
            in: snapshot
        ))
        XCTAssertFalse(ownership.owns(sourceAtomIDs: [0], in: snapshot))
        XCTAssertFalse(ownership.owns(
            sourceAtomIDs: [secondAtom.index],
            in: TranscriptSnapshot(snapshot.text + " Changed")
        ))
    }

    func testASRPreflightDropsOverlapBeforeItConsumesVerifierBudget() {
        let snapshot = TranscriptSnapshot("reblancing servce")
        let ownership = ContextualASRProposalOwnership(
            snapshotID: snapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(
                location: 0,
                length: (snapshot.text as NSString).length
            )
        )
        let proposals = [
            ContextualASRProposal(
                sourceAtomIDs: [0],
                replacementTokens: ["rebalancing"],
                ownership: ownership
            ),
            ContextualASRProposal(
                sourceAtomIDs: [0],
                replacementTokens: ["reblancingg"],
                ownership: ownership
            ),
            ContextualASRProposal(
                sourceAtomIDs: [1],
                replacementTokens: ["service"],
                ownership: ownership
            ),
        ]

        let eligible = SourceFirstSemanticPlanValidator()
            .deterministicallyEligibleASRProposals(
                proposals,
                snapshot: snapshot,
                mode: .general,
                glossaryTerms: [],
                tokenEvidence: [],
                reservedSourceRanges: []
            )

        XCTAssertEqual(eligible.map(\.sourceAtomIDs), [[0], [1]])
        XCTAssertEqual(
            eligible.map(\.replacementTokens),
            [["rebalancing"], ["service"]]
        )
    }

    func testFinalASRLedgerRejectsPairwiseOverlap() {
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: "reblancing servce",
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: []
        )
        let proposals = [
            ContextualASRProposal(
                sourceAtomIDs: [0],
                replacementTokens: ["rebalancing"],
                verifierAccepted: true
            ),
            ContextualASRProposal(
                sourceAtomIDs: [0],
                replacementTokens: ["reblancingg"],
                verifierAccepted: true
            ),
            ContextualASRProposal(
                sourceAtomIDs: [1],
                replacementTokens: ["service"],
                verifierAccepted: true
            ),
        ]

        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: proposals),
            to: preparation,
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "rebalancing service")
        XCTAssertEqual(result.diagnostics.selectedASROperationIDs.count, 2)
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
            "asr.overlap"
        ))
    }

    func testSixtyFifthGlossaryTermCannotChangeASRPolicyOrSnapshotIdentity() {
        let validator = SourceFirstSemanticPlanValidator()
        let first64 = (0..<64).map { "term\($0)" }
        let glossary = first64 + ["reblancing"]
        let preparation = validator.prepare(
            text: "reblancing",
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: glossary
        )
        XCTAssertEqual(
            preparation.snapshot.id,
            TranscriptSnapshot(
                "reblancing",
                glossaryTerms: first64
            ).id
        )
        XCTAssertEqual(
            TranscriptSnapshot.effectiveGlossaryTerms(glossary),
            first64
        )

        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [0],
                    replacementTokens: ["rebalancing"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: glossary,
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "rebalancing")
        XCTAssertFalse(result.diagnostics.rejected.map(\.code).contains(
            "asr.forbiddenSpan"
        ))
    }

    func testBaselineChunkContributionHasNoModelAuthority() {
        let proposal = ContextualASRProposal(
            sourceAtomIDs: [0],
            replacementTokens: ["replacement"],
            verifierAccepted: true
        )
        let contribution = SemanticEditingChunkContribution(
            selectedOptionalOperationIDs: ["optional-id"],
            contextualASRProposals: [proposal],
            formattedText: "Model formatting.",
            usedBaseline: true
        )

        XCTAssertTrue(contribution.selectedOptionalOperationIDs.isEmpty)
        XCTAssertTrue(contribution.contextualASRProposals.isEmpty)
        XCTAssertNil(contribution.formattedText)
    }

    func testOptionalDeletionVerifierAppliesOnlyIndependentAgreement() {
        let resolution = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: ["o1", "o2", "o3"],
            selectorIDs: ["o1", "o2"],
            verifierIDs: ["o1", "o3"],
            chunkIndex: 4
        )

        XCTAssertEqual(resolution.selectorIDs, ["o1", "o2"])
        XCTAssertEqual(resolution.verifierIDs, ["o1", "o3"])
        XCTAssertEqual(resolution.appliedIDs, ["o1"])
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: resolution.rejections.map {
                ($0.operationID, $0.reasonCode)
            }),
            [
                "o2": "ops.optionalVerifierRejected",
                "o3": "ops.optionalVerifierOnlyAcceptance",
            ]
        )
        XCTAssertTrue(resolution.rejections.allSatisfy { $0.chunkIndex == 4 })
    }

    func testOptionalDeletionVerifierFailsClosedForMalformedUnknownAndDuplicateIDs() {
        let malformed = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: ["o1", "o2"],
            selectorIDs: ["o1"],
            verifierIDs: nil
        )
        XCTAssertTrue(malformed.appliedIDs.isEmpty)
        XCTAssertEqual(
            Set(malformed.rejections.map(\.reasonCode)),
            ["ops.optionalVerifierMalformedResponse"]
        )

        let invalid = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: ["o1", "o2"],
            selectorIDs: ["o1", "o2"],
            verifierIDs: ["o1", "unknown", "o1"]
        )
        XCTAssertTrue(invalid.appliedIDs.isEmpty)
        XCTAssertTrue(invalid.verifierIDs.isEmpty)
        XCTAssertTrue(invalid.diagnosticCodes.contains(
            "ops.optionalVerifierUnknownID"
        ))
        XCTAssertTrue(invalid.diagnosticCodes.contains(
            "ops.optionalVerifierDuplicateID"
        ))
        XCTAssertEqual(
            Set(invalid.rejections.map(\.reasonCode)),
            ["ops.optionalVerifierInvalidResponse"]
        )
    }

    func testOptionalDeletionVerifierFailureAndStaleCandidatePreserveEverything() {
        let unavailable = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: ["o1", "o2"],
            selectorIDs: ["o1", "o2"],
            verifierIDs: nil,
            verifierFailureCode: "ops.optionalVerifierUnavailable.assets"
        )
        XCTAssertTrue(unavailable.appliedIDs.isEmpty)
        XCTAssertEqual(
            Set(unavailable.rejections.map(\.reasonCode)),
            ["ops.optionalVerifierUnavailable.assets"]
        )

        let stale = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: ["o1", "o2"],
            selectorIDs: ["o1", "o2"],
            verifierIDs: ["o1", "o2"],
            staleSuppliedIDs: ["o2"]
        )
        XCTAssertTrue(stale.appliedIDs.isEmpty)
        XCTAssertTrue(stale.verifierIDs.isEmpty)
        XCTAssertEqual(
            Set(stale.rejections.map(\.reasonCode)),
            ["ops.optionalVerifierStaleCandidate"]
        )
    }

    func testVerifierDisagreementPreservesParentAndDoesNotActivateDerivedChildren() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en-US")
        let preparation = validator.prepare(
            text: "Okay, ship now.",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let parent = try XCTUnwrap(preparation.optionalOperations.first)
        XCTAssertTrue(preparation.derivedOperations.contains {
            $0.parentOperationID == parent.operationID
        })

        let result = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [parent.id],
                selectorOptionalOperationIDs: [parent.id],
                verifierOptionalOperationIDs: []
            ),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, preparation.baseline.text)
        XCTAssertEqual(result.diagnostics.selectorSemanticOperationIDs, [parent.id])
        XCTAssertTrue(result.diagnostics.verifierSemanticOperationIDs.isEmpty)
        XCTAssertTrue(result.diagnostics.intersectedSemanticOperationIDs.isEmpty)
        XCTAssertTrue(result.diagnostics.appliedSemanticOperationIDs.isEmpty)
        XCTAssertFalse(result.appliedOperations.contains {
            $0.parentOperationID == parent.operationID
        })
        XCTAssertTrue(result.diagnostics.rejected.contains {
            $0.operationID == parent.id
                && $0.code == "ops.optionalVerifierRejected"
        })

        let agreed = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [parent.id],
                selectorOptionalOperationIDs: [parent.id],
                verifierOptionalOperationIDs: [parent.id]
            ),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertNotEqual(agreed.text, preparation.baseline.text)
        XCTAssertTrue(agreed.appliedOperations.contains {
            $0.parentOperationID == parent.operationID
        })
    }

    func testRequestPassesSnapshotOnlyProtectedSpansIntoChunking() throws {
        let text = "Intro Alpha.\nBeta suffix. End."
        let snapshot = TranscriptSnapshot(
            text,
            glossaryTerms: ["Alpha.\nBeta"]
        )
        let request = SemanticEditingRequest(
            text: text,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: ["Alpha.\nBeta"],
            snapshot: snapshot,
            pipelineVersion: SemanticEditingPipelineVersion.v5
        )
        let glossaryRange = try XCTUnwrap(
            snapshot.protectedSpans.first(where: {
                $0.literal == "Alpha.\nBeta"
            })?.range
        )
        XCTAssertTrue(request.sourceFirstAtomicRanges.contains(glossaryRange))

        let chunker = TranscriptChunker(maximumChunks: 8)
        XCTAssertNoThrow(try chunker.plan(
            for: text,
            maximumEstimatedTokens: 8
        ))
        XCTAssertThrowsError(try chunker.plan(
            for: text,
            maximumEstimatedTokens: 8,
            atomicRanges: request.sourceFirstAtomicRanges
        ))
    }

    func testRequestKeepsOptionalParentAndDerivedCapitalizationInOneAtomicRange() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: "Okay, ship now.",
            mode: .prompt,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: []
        )
        let parent = try XCTUnwrap(preparation.optionalOperations.first)
        let bundleMembers = preparation.derivedOperations.filter {
            $0.parentOperationID == parent.operationID
        }
        XCTAssertTrue(bundleMembers.contains { $0.kind == .boundedNormalization })
        XCTAssertTrue(bundleMembers.contains { $0.kind == .capitalization })
        let request = SemanticEditingRequest(
            text: preparation.baseline.text,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            mode: .prompt,
            snapshot: preparation.snapshot,
            mandatoryOperations: preparation.mandatoryOperations,
            optionalOperations: preparation.optionalOperations,
            derivedOperations: preparation.derivedOperations,
            pipelineVersion: SemanticEditingPipelineVersion.v5
        )

        let completeBundleRange = bundleMembers.reduce(parent.sourceRange) {
            NSUnionRange($0, $1.sourceRange)
        }
        XCTAssertTrue(request.sourceFirstAtomicRanges.contains(completeBundleRange))
    }

    func testTimedOutNonCooperativeOperationKeepsSerializationLease() async throws {
        let gate = SemanticEditingOperationGate()
        let operation = NonCooperativeEditingProbe()
        let secondEntry = EditingEntryProbe()

        let firstCaller = Task { () -> Error? in
            await gate.acquire()
            do {
                _ = try await withAbandoningTimeout(
                    seconds: 0.1,
                    operation: {
                        await operation.suspendIgnoringCancellation()
                        return true
                    },
                    onOperationTermination: {
                        await operation.markTerminated()
                        await gate.release()
                    }
                )
                return nil
            } catch {
                return error
            }
        }

        await operation.waitUntilStarted()
        let firstError = await firstCaller.value
        guard let semanticError = firstError as? SemanticEditingError,
              case .timedOut = semanticError else {
            return XCTFail("Expected the caller to receive the bounded timeout")
        }
        let terminatedAfterTimeout = await operation.didTerminate
        XCTAssertFalse(terminatedAfterTimeout)

        let secondCaller = Task {
            await gate.acquire()
            await secondEntry.markEntered()
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        let overlappedAbandonedOperation = await secondEntry.didEnter
        XCTAssertFalse(overlappedAbandonedOperation)

        await operation.release()
        await secondCaller.value
        let terminatedAfterRelease = await operation.didTerminate
        let secondEnteredAfterRelease = await secondEntry.didEnter
        XCTAssertTrue(terminatedAfterRelease)
        XCTAssertTrue(secondEnteredAfterRelease)
    }

    func testQueuedOperationTimesOutWithoutOverlappingLeaseOwner() async throws {
        let gate = SemanticEditingOperationGate()
        let operation = NonCooperativeEditingProbe()
        let secondEntry = EditingEntryProbe()

        let firstCaller = Task { () -> Error? in
            do {
                _ = try await withAbandoningTimeout(seconds: 0.1, operation: {
                    await gate.acquire()
                    await operation.suspendIgnoringCancellation()
                    await gate.release()
                    return true
                })
                return nil
            } catch {
                return error
            }
        }
        await operation.waitUntilStarted()
        _ = await firstCaller.value

        let queued = Task { () -> Error? in
            do {
                _ = try await withAbandoningTimeout(seconds: 0.1, operation: {
                    await gate.acquire()
                    await secondEntry.markEntered()
                    await gate.release()
                    return true
                })
                return nil
            } catch {
                return error
            }
        }
        let queuedError = await queued.value
        guard let semanticError = queuedError as? SemanticEditingError,
              case .timedOut = semanticError else {
            return XCTFail("Queued callers must receive their own bounded timeout")
        }
        let enteredBeforeRelease = await secondEntry.didEnter
        XCTAssertFalse(enteredBeforeRelease)

        await operation.release()
        let drained = ContinuousClock().now.advanced(by: .seconds(1))
        while ContinuousClock().now < drained, !(await secondEntry.didEnter) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let enteredAfterRelease = await secondEntry.didEnter
        XCTAssertTrue(enteredAfterRelease)
    }

    func testProtectedCleanupPreservesLiteralQuotationUnitURLAndCode() {
        let source = "Um, return the literal word um, keep \"uh\", measure 5 um, visit https://example.com/erm, call foo(), uh, then stop."

        let result = TranscriptCleanupService().clean(source, languageCode: "en")

        XCTAssertEqual(
            result,
            "Return the literal word um, keep \"uh\", measure 5 um, visit https://example.com/erm, call foo(), then stop."
        )
    }

    func testMandatoryBaselineSurvivesGenerationFailure() async throws {
        let service = ScriptedV5SemanticService(.fail)
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: service)
        let outcome = try await pipeline.process(
            transcript("Um, we need 20 billion—oh, sorry—200 billion and and tests."),
            settings: settings(),
            purpose: .dictation
        )

        let result = try XCTUnwrap(outcome.transcript)
        XCTAssertEqual(result.finalText, "We need 200 billion and tests.")
        XCTAssertEqual(result.deterministicText, result.finalText)
        guard case .fallback(.deadlineExceeded) = result.semanticEditingOutcome else {
            return XCTFail("Expected mandatory-baseline timeout fallback")
        }
    }

    func testModelSelectsOnlyHostGeneratedOperationID() async throws {
        let service = ScriptedV5SemanticService(.selectFirstOptional(formatted: "Ship now."))
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: service)
        let outcome = try await pipeline.process(
            transcript("Okay, ship now."),
            settings: settings(),
            purpose: .dictation
        )

        let result = try XCTUnwrap(outcome.transcript)
        XCTAssertEqual(result.finalText, "Ship now.")
        XCTAssertEqual(result.semanticEditingOutcome, .edited)
        XCTAssertEqual(
            result.semanticPromptVersion,
            SemanticEditingPromptRevision.v5OperationSelector
        )
        let diagnostics = result.semanticEditingDiagnostics
        XCTAssertEqual(diagnostics.selectedSemanticOperationIDs.count, 1)
        XCTAssertEqual(diagnostics.appliedCount, 3)
        XCTAssertTrue(Set(diagnostics.selectedSemanticOperationIDs).isSubset(
            of: Set(diagnostics.appliedOperationIDs)
        ))
        XCTAssertEqual(
            Set(diagnostics.appliedOperationRecords.map(\.operationKind)),
            Set(["optionalDiscourse", "boundedNormalization", "capitalization"])
        )
    }

    func testUnknownAndDuplicateIDsAreIgnoredWithoutDiscardingSafeSelection() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "Okay, ship now.",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let id = try! XCTUnwrap(preparation.optionalOperations.first?.id)
        let result = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [id, id, "unknown"],
                selectorOptionalOperationIDs: [id, id, "unknown"],
                verifierOptionalOperationIDs: [id],
                formattedText: "Ship now."
            ),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "Ship now.")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains("ops.duplicateID"))
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains("ops.unknownID"))
    }

    func testAmbiguousGlobalOptionalIDFailsClosed() {
        let validator = SourceFirstSemanticPlanValidator()
        let source = "Alpha beta. Gamma delta."
        let snapshot = TranscriptSnapshot(source)
        let firstRange = (source as NSString).range(of: "Alpha ")
        let secondRange = (source as NSString).range(of: "Gamma ")
        let first = SourceEditOperation(
            transportAliasID: "collision",
            snapshotID: snapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: firstRange,
            expectedSource: "Alpha ",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "Alpha"),
            atomIndices: snapshot.atomIndices(intersecting: firstRange)
        )
        let second = SourceEditOperation(
            transportAliasID: "collision",
            snapshotID: snapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: secondRange,
            expectedSource: "Gamma ",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "Gamma"),
            atomIndices: snapshot.atomIndices(intersecting: secondRange)
        )
        let preparation = SourceFirstPreparation(
            snapshot: snapshot,
            candidates: SourceEditCandidateSet(
                mandatoryHesitations: [],
                mandatoryAbandonedStarts: [],
                optionalDiscourse: [first, second],
                exactRepetitions: [],
                explicitCorrections: [],
                derivedOperations: []
            ),
            mandatoryOperations: [],
            optionalOperations: [first, second],
            derivedOperations: [],
            baseline: SourceEditLedger(snapshot: snapshot).applyValidated([])
        )

        let result = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: ["collision"],
                selectorOptionalOperationIDs: ["collision"],
                verifierOptionalOperationIDs: ["collision"]
            ),
            to: preparation,
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, source)
        XCTAssertTrue(result.diagnostics.rejected.contains {
            $0.code == "ops.ambiguousID" && $0.operationID == "collision"
        })
        if #available(macOS 26.0, *) {
            XCTAssertFalse(AppleSemanticEditingService
                .hasUnambiguousOperationIdentities([first, second]))
            XCTAssertTrue(AppleSemanticEditingService
                .hasUnambiguousOperationIdentities([first, first]))
        }
    }

    @available(macOS 26.0, *)
    func testChunkLocalAliasesCanReuseO1WithoutGlobalIDLeakage() {
        let firstSnapshot = TranscriptSnapshot("Okay, alpha.")
        let secondSnapshot = TranscriptSnapshot("So, beta.")
        let firstRange = (firstSnapshot.text as NSString).range(of: "Okay, ")
        let secondRange = (secondSnapshot.text as NSString).range(of: "So, ")
        let first = SourceEditOperation(
            snapshotID: firstSnapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: firstRange,
            expectedSource: "Okay, ",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "okay"),
            atomIndices: [0]
        )
        let second = SourceEditOperation(
            snapshotID: secondSnapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: secondRange,
            expectedSource: "So, ",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "so"),
            atomIndices: [0]
        )
        let firstAliases = AppleSemanticEditingService
            .localOptionalOperationAliases([first])
        let secondAliases = AppleSemanticEditingService
            .localOptionalOperationAliases([second])

        XCTAssertEqual(Set(firstAliases.keys), ["o1"])
        XCTAssertEqual(Set(secondAliases.keys), ["o1"])
        XCTAssertEqual(
            AppleSemanticEditingService.globalOperationIDs(
                for: ["o1"], operationsByLocalID: firstAliases
            ),
            [first.id]
        )
        XCTAssertEqual(
            AppleSemanticEditingService.globalOperationIDs(
                for: ["o1"], operationsByLocalID: secondAliases
            ),
            [second.id]
        )
        XCTAssertNotEqual(first.id, second.id)
    }

    @available(macOS 26.0, *)
    func testChunkLocalAliasesAndPromptOrderingFollowSourcePositionPastO9() {
        let source = "a b c d e f g h i j k l"
        let snapshot = TranscriptSnapshot(source)
        let sourceNSString = source as NSString
        let operations = snapshot.atoms.prefix(12).map { atom in
            SourceEditOperation(
                snapshotID: snapshot.id,
                kind: .optionalDiscourse,
                disposition: .optional,
                sourceRange: atom.range,
                expectedSource: sourceNSString.substring(with: atom.range),
                replacement: "",
                evidence: .mechanicallyEligibleDiscourse(term: "candidate"),
                atomIndices: [atom.index]
            )
        }

        let aliases = AppleSemanticEditingService
            .localOptionalOperationAliases(Array(operations.reversed()))
        let orderedIDs = AppleSemanticEditingService
            .sourceOrderedLocalOperationIDs(aliases)

        XCTAssertEqual(orderedIDs, (1...12).map { "o\($0)" })
        XCTAssertEqual(aliases["o1"]?.sourceRange, snapshot.atoms[0].range)
        XCTAssertEqual(aliases["o10"]?.sourceRange, snapshot.atoms[9].range)
        XCTAssertEqual(aliases["o12"]?.sourceRange, snapshot.atoms[11].range)
        let firstAnchor = AppleSemanticEditingService.operationAnchorDescriptor(
            operations[0]
        )
        let secondAnchor = AppleSemanticEditingService.operationAnchorDescriptor(
            operations[1]
        )
        XCTAssertEqual(firstAnchor, "utf16=0:1; atomIDs=[0]")
        XCTAssertEqual(secondAnchor, "utf16=2:1; atomIDs=[1]")
        XCTAssertNotEqual(firstAnchor, secondAnchor)
    }

    func testOptionalDiscourseSelectionIsRejectedForIncompleteTail() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let source = "Okay, draft the migration plan, and then wait, I also need"
        let preparation = validator.prepare(
            text: source,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let id = try XCTUnwrap(preparation.optionalOperations.first?.id)
        let result = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [id],
                selectorOptionalOperationIDs: [id],
                verifierOptionalOperationIDs: [id]
            ),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, source)
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
            "ops.optionalPolicyRejected"
        ))
    }

    func testBasicallySelectionUsesActualProtectedSpanOverlap() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let source = "Basically, run tool --dry-run with <input_path> when count >= 10."
        let preparation = validator.prepare(
            text: source,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let id = try XCTUnwrap(preparation.optionalOperations.first?.id)
        let result = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [id],
                selectorOptionalOperationIDs: [id],
                verifierOptionalOperationIDs: [id]
            ),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(
            result.text,
            "Run tool --dry-run with <input_path> when count >= 10."
        )
        XCTAssertFalse(result.diagnostics.rejected.map(\.code).contains(
            "ops.optionalPolicyRejected"
        ))

        let protectedRange = try XCTUnwrap(
            preparation.snapshot.protectedSpans.first(where: {
                $0.literal == "<input_path>"
            })?.range
        )
        let overlapping = SourceEditOperation(
            snapshotID: preparation.snapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: protectedRange,
            expectedSource: "<input_path>",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "injected-overlap"),
            atomIndices: preparation.snapshot.atomIndices(
                intersecting: protectedRange
            )
        )
        let overlapPreparation = SourceFirstPreparation(
            snapshot: preparation.snapshot,
            candidates: preparation.candidates,
            mandatoryOperations: preparation.mandatoryOperations,
            optionalOperations: [overlapping],
            derivedOperations: [],
            baseline: preparation.baseline
        )
        let overlapResult = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [overlapping.id],
                selectorOptionalOperationIDs: [overlapping.id],
                verifierOptionalOperationIDs: [overlapping.id]
            ),
            to: overlapPreparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(overlapResult.text, source)
        XCTAssertTrue(overlapResult.diagnostics.rejected.map(\.code).contains(
            "ops.optionalPolicyRejected"
        ))
    }

    func testGapSafeFormattingKeepsFooParenthesesButAcceptsIndependentComma() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "Okay, ship now foo().",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let id = try! XCTUnwrap(preparation.optionalOperations.first?.id)
        let result = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [id],
                selectorOptionalOperationIDs: [id],
                verifierOptionalOperationIDs: [id],
                formattedText: "Ship now, foo."
            ),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "Ship now, foo().")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains("format.unsafeGap"))
    }

    func testFormattingKeepsIntrawordPunctuationImmutableAndAcceptsIndependentGaps() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "Use source-first editing and stop.",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(
                formattedText: "Use source first editing, and stop!"
            ),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "Use source-first editing, and stop!")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains("format.unsafeGap"))
    }

    func testFormattingRecoversOwnedGapsOutsideLexicalMismatch() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "Ship alpha now and stop.",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(
                formattedText: "Ship beta now, and stop!"
            ),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "Ship alpha now, and stop!")
        XCTAssertTrue(
            result.diagnostics.rejected.map(\.code).contains("format.lexicalAtomMismatch")
        )
    }

    func testVerifiedBoundedContextualASRRepairIsSourceAnchored() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "run shard reblancing now",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [2],
                    replacementTokens: ["rebalancing"],
                    rationale: "malformed recognition fragment",
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "run shard rebalancing now")
        XCTAssertEqual(
            result.appliedOperations.last?.kind,
            .contextualASRCorrection
        )
        let operation = try! XCTUnwrap(result.appliedOperations.last)
        XCTAssertEqual(result.diagnostics.selectedASROperationIDs, [operation.id])
        let record = try! XCTUnwrap(
            result.diagnostics.appliedOperationRecords.first {
                $0.operationID == operation.id
            }
        )
        XCTAssertEqual(record.operationKind, "contextualASRCorrection")
        XCTAssertEqual(record.expectedSource, "reblancing")
        XCTAssertEqual(record.replacement, "rebalancing")
        XCTAssertEqual(record.verifierAccepted, true)
    }

    func testSanitizedReal003And008ShortASRRepairsRequireVerifiedProposals() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let cases = [
            ("the diagram names a brakewater here", "brakewater", "breakwater"),
            ("the recording rendered cache as cash", "cash", "cache"),
        ]

        for (source, malformed, replacement) in cases {
            let preparation = validator.prepare(
                text: source,
                mode: .general,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: []
            )
            let atom = try XCTUnwrap(preparation.snapshot.atoms.first(where: {
                $0.surface == malformed
            }))
            let ownership = ContextualASRProposalOwnership(
                snapshotID: preparation.snapshot.id,
                chunkIndex: 0,
                sourceRange: NSRange(
                    location: 0,
                    length: (source as NSString).length
                )
            )
            XCTAssertTrue(validator.isDeterministicallyEligibleASRProposal(
                ContextualASRProposal(
                    sourceAtomIDs: [atom.index],
                    replacementTokens: [replacement],
                    ownership: ownership
                ),
                snapshot: preparation.snapshot,
                mode: .general,
                glossaryTerms: [],
                tokenEvidence: []
            ))
            let formattedOnly = validator.apply(
                GeneratedSemanticPlan(
                    formattedText: source.replacingOccurrences(
                        of: malformed,
                        with: replacement
                    )
                ),
                to: preparation,
                mode: .general,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: [],
                tokenEvidence: []
            )
            XCTAssertEqual(formattedOnly.text, source)
            XCTAssertTrue(formattedOnly.diagnostics.rejected.map(\.code).contains(
                "format.lexicalAtomMismatch"
            ))

            let unverified = validator.apply(
                GeneratedSemanticPlan(contextualASRProposals: [
                    ContextualASRProposal(
                        sourceAtomIDs: [atom.index],
                        replacementTokens: [replacement],
                        verifierAccepted: false
                    )
                ]),
                to: preparation,
                mode: .general,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: [],
                tokenEvidence: []
            )
            XCTAssertEqual(unverified.text, source)
            XCTAssertTrue(unverified.diagnostics.rejected.map(\.code).contains(
                "asr.verifierRejected"
            ))

            let verified = validator.apply(
                GeneratedSemanticPlan(contextualASRProposals: [
                    ContextualASRProposal(
                        sourceAtomIDs: [atom.index],
                        replacementTokens: [replacement],
                        verifierAccepted: true
                    )
                ]),
                to: preparation,
                mode: .general,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: [],
                tokenEvidence: []
            )
            XCTAssertEqual(
                verified.text,
                source.replacingOccurrences(of: malformed, with: replacement)
            )
            XCTAssertEqual(
                verified.appliedOperations.last?.kind,
                .contextualASRCorrection
            )
        }
    }

    func testSemanticDiagnosticsDecodeOlderPersistedPayloads() throws {
        let diagnostics = try JSONDecoder().decode(
            SemanticEditingDiagnostics.self,
            from: Data("{}".utf8)
        )

        XCTAssertTrue(diagnostics.appliedOperationIDs.isEmpty)
        XCTAssertTrue(diagnostics.selectedSemanticOperationIDs.isEmpty)
        XCTAssertTrue(diagnostics.selectedASROperationIDs.isEmpty)
        XCTAssertTrue(diagnostics.appliedOperationRecords.isEmpty)
        XCTAssertTrue(diagnostics.rejectedOperationRecords.isEmpty)
    }

    func testContextualASRRejectsMultiwordOrProtectedReplacementEntries() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "deploy reblancing now",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )

        for replacement in [["rebalancing now"], ["REBALANCING"], ["rebalancing2"]] {
            let result = validator.apply(
                GeneratedSemanticPlan(contextualASRProposals: [
                    ContextualASRProposal(
                        sourceAtomIDs: [1],
                        replacementTokens: replacement,
                        verifierAccepted: true
                    )
                ]),
                to: preparation,
                mode: .general,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: [],
                tokenEvidence: []
            )

            XCTAssertEqual(result.text, "deploy reblancing now")
            XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
                "asr.invalidReplacementTokens"
            ))
        }
    }

    func testContextualASRRejectsContainmentThatAppendsLexicalContent() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "deploy safely",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [0],
                    replacementTokens: ["deploynow"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "deploy safely")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
            "asr.insufficientSimilarity"
        ))
    }

    func testContextualASRRejectsAnExtraReplacementToken() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "reblancing shards",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [0],
                    replacementTokens: ["rebalancing", "now"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "reblancing shards")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
            "asr.invalidTokenCardinality"
        ))
    }

    func testContextualASRRejectsUnrelatedTokenHiddenByLongUnchangedNeighbor() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "internationalization okay",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [0, 1],
                    replacementTokens: ["internationalization", "ship"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "internationalization okay")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
            "asr.insufficientSimilarity"
        ))
    }

    func testContextualASRRejectsLexicalAffixHiddenInsideOneToken() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "configuration",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        for replacement in ["configurationnow", "nowconfiguration"] {
            let result = validator.apply(
                GeneratedSemanticPlan(contextualASRProposals: [
                    ContextualASRProposal(
                        sourceAtomIDs: [0],
                        replacementTokens: [replacement],
                        verifierAccepted: true
                    )
                ]),
                to: preparation,
                mode: .general,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: [],
                tokenEvidence: []
            )

            XCTAssertEqual(result.text, "configuration")
            XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
                "asr.insufficientSimilarity"
            ))
        }
    }

    func testContextualASRAllowsVerifiedFragmentConsolidation() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "start re balancing now",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [1, 2],
                    replacementTokens: ["rebalancing"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "start rebalancing now")
        XCTAssertEqual(result.appliedOperations.last?.kind, .contextualASRCorrection)
    }

    func testContextualASRRejectsApostropheModalityInsertion() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "well ship",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [0],
                    replacementTokens: ["we'll"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "well ship")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
            "asr.insufficientSimilarity"
        ))
    }

    func testASRConfidenceUsesLosslesslyAlignedSubwordEvidence() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "run shard reblancing now",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let evidence = [
            EngineTranscriptTokenEvidence(token: "run", confidence: 0.9, startTime: 0, endTime: 0.1),
            EngineTranscriptTokenEvidence(token: "shard", confidence: 0.8, startTime: 0.1, endTime: 0.2),
            EngineTranscriptTokenEvidence(token: "re", confidence: 0.2, startTime: 0.2, endTime: 0.3),
            EngineTranscriptTokenEvidence(token: "blancing", confidence: 0.4, startTime: 0.3, endTime: 0.4),
            EngineTranscriptTokenEvidence(token: "now", confidence: 0.9, startTime: 0.4, endTime: 0.5)
        ]
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [2],
                    replacementTokens: ["rebalancing"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: evidence
        )

        let operation = try XCTUnwrap(result.appliedOperations.last)
        guard case .contextualASR(let confidence, _) = operation.evidence else {
            return XCTFail("Expected contextual ASR evidence")
        }
        XCTAssertEqual(try XCTUnwrap(confidence), 0.3, accuracy: 0.001)
    }

    func testSanitizedReal006GlossaryNeverBypassesProtectedSpansOrVerifier() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let source = "the fictional tool called KestreelIndex reads the note"
        let glossary = ["KestrelIndex"]
        let preparation = validator.prepare(
            text: source,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: glossary
        )
        XCTAssertEqual(preparation.baseline.text, source)
        XCTAssertFalse(preparation.baseline.applied.contains {
            $0.kind == .glossaryCorrection
        })
        let atom = try XCTUnwrap(preparation.snapshot.atoms.first(where: {
            $0.surface == "KestreelIndex"
        }))

        let unverified = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [atom.index],
                    replacementTokens: ["KestrelIndex"],
                    verifierAccepted: false
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: glossary,
            tokenEvidence: []
        )
        XCTAssertEqual(unverified.text, source)

        let verified = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [atom.index],
                    replacementTokens: ["KestrelIndex"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: glossary,
            tokenEvidence: []
        )
        XCTAssertEqual(verified.text, source)
        XCTAssertTrue(
            verified.diagnostics.rejected.map(\.code).contains(
                "asr.forbiddenSpan"
            )
        )

        let fragmented = validator.prepare(
            text: "deploy VOCL kit now",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: ["VoklKit"]
        )
        XCTAssertEqual(fragmented.baseline.text, "deploy VOCL kit now")
        XCTAssertFalse(fragmented.mandatoryOperations.contains {
            $0.kind == .glossaryCorrection
        })

        let exactThenWord = validator.prepare(
            text: "Name KestrelIndex, and preserve its spelling.",
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: ["KestrelIndex"]
        )
        XCTAssertEqual(
            exactThenWord.baseline.text,
            "Name KestrelIndex, and preserve its spelling."
        )
        XCTAssertFalse(exactThenWord.mandatoryOperations.contains {
            $0.kind == .glossaryCorrection
        })
    }

    func testVerifiedUnprotectedGlossaryRepairRetainsGlossaryEvidence() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let source = "rebalance the reblancing service"
        let glossary = ["rebalancing"]
        let preparation = validator.prepare(
            text: source,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: glossary
        )
        let atom = try XCTUnwrap(preparation.snapshot.atoms.first(where: {
            $0.surface == "reblancing"
        }))

        let unverified = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [atom.index],
                    replacementTokens: ["rebalancing"],
                    verifierAccepted: false
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: glossary,
            tokenEvidence: []
        )
        XCTAssertEqual(unverified.text, source)

        let verified = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [atom.index],
                    replacementTokens: ["rebalancing"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .general,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: glossary,
            tokenEvidence: []
        )
        XCTAssertEqual(verified.text, "rebalance the rebalancing service")
        let operation = try XCTUnwrap(verified.appliedOperations.last)
        XCTAssertEqual(operation.kind, .glossaryCorrection)
        XCTAssertEqual(operation.disposition, .optional)
        guard case .glossary(let term) = operation.evidence else {
            return XCTFail("Expected glossary evidence")
        }
        XCTAssertEqual(term, "rebalancing")
        let record = try XCTUnwrap(
            verified.diagnostics.appliedOperationRecords.last
        )
        XCTAssertEqual(record.evidenceCategory, "glossary")
        XCTAssertEqual(record.verifierAccepted, true)
    }

    func testCorrectionPunctuationRemainsMandatoryBaseline() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let correction = validator.prepare(
            text: "Use 20 billion tokens—oh, sorry, 200 billion tokens—and don't change the tokenizer.",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        XCTAssertEqual(
            correction.baseline.text,
            "Use 200 billion tokens, and don't change the tokenizer."
        )
        XCTAssertTrue(correction.baseline.applied.contains { $0.kind == .boundedNormalization })
    }

    func testContextualASRNeverTouchesProtectedNumber() {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "ship 50 copies",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [1],
                    replacementTokens: ["15"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "ship 50 copies")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains("asr.forbiddenSpan"))
    }

    func testContextualASRNeverTouchesPlainFunctionCall() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let preparation = validator.prepare(
            text: "call foo() now",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let foo = try XCTUnwrap(
            preparation.snapshot.atoms.first { $0.surface == "foo" }
        )
        let result = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [foo.index],
                    replacementTokens: ["food"],
                    verifierAccepted: true
                )
            ]),
            to: preparation,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "call foo() now")
        XCTAssertTrue(result.diagnostics.rejected.map(\.code).contains(
            "asr.forbiddenSpan"
        ))
    }

    func testContextualASRNeverTouchesSpokenNumbersOrSemanticAnchors() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en")
        let cases = [
            ("ship thirty copies", "thirty", "thirsty"),
            ("this is likely enough", "likely", "lightly"),
            ("the change is required", "required", "rewired"),
            ("I sort of agree", "sort", "port"),
            ("I kind of agree", "kind", "mind"),
            ("I want the safer option", "want", "wont"),
        ]

        for (source, protectedWord, replacement) in cases {
            let preparation = validator.prepare(
                text: source,
                mode: .prompt,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: []
            )
            let atomID = try XCTUnwrap(
                preparation.snapshot.atoms.first {
                    $0.normalized == protectedWord
                }?.index
            )
            let result = validator.apply(
                GeneratedSemanticPlan(contextualASRProposals: [
                    ContextualASRProposal(
                        sourceAtomIDs: [atomID],
                        replacementTokens: [replacement],
                        verifierAccepted: true
                    )
                ]),
                to: preparation,
                mode: .prompt,
                locale: locale,
                removeFillerWords: true,
                glossaryTerms: [],
                tokenEvidence: []
            )

            XCTAssertEqual(result.text, source)
            XCTAssertTrue(
                result.diagnostics.rejected.map(\.code).contains("asr.forbiddenSpan"),
                "Expected ASR rejection for \(protectedWord)"
            )
        }
    }

    func testGlossaryEvidenceCannotOverrideModalityAnchors() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let locale = Locale(identifier: "en-US")

        let replacementAnchor = validator.prepare(
            text: "This is most important.",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: ["must"]
        )
        let most = try XCTUnwrap(replacementAnchor.snapshot.atoms.first {
            $0.normalized == "most"
        })
        let attemptedReplacementAnchor = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [most.index],
                    replacementTokens: ["must"],
                    verifierAccepted: true
                )
            ]),
            to: replacementAnchor,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: ["must"],
            tokenEvidence: []
        )
        XCTAssertEqual(attemptedReplacementAnchor.text, "This is most important.")
        XCTAssertTrue(
            attemptedReplacementAnchor.diagnostics.selectedASROperationIDs.isEmpty
        )

        let sourceAnchor = validator.prepare(
            text: "We must preserve this.",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: ["mast"]
        )
        let must = try XCTUnwrap(sourceAnchor.snapshot.atoms.first {
            $0.normalized == "must"
        })
        let attemptedSourceAnchor = validator.apply(
            GeneratedSemanticPlan(contextualASRProposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [must.index],
                    replacementTokens: ["mast"],
                    verifierAccepted: true
                )
            ]),
            to: sourceAnchor,
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: ["mast"],
            tokenEvidence: []
        )
        XCTAssertEqual(attemptedSourceAnchor.text, "We must preserve this.")

        let fragmented = validator.prepare(
            text: "It may be ready.",
            mode: .prompt,
            locale: locale,
            removeFillerWords: true,
            glossaryTerms: ["maybe"]
        )
        XCTAssertEqual(fragmented.baseline.text, "It may be ready.")
        XCTAssertFalse(fragmented.mandatoryOperations.contains {
            $0.kind == .glossaryCorrection
        })
    }

    func testRequiredCleanupCannotReportUnchanged() async throws {
        let service = ScriptedV5SemanticService(.emptyPlan)
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: service)
        let outcome = try await pipeline.process(
            transcript("Um, ship now."),
            settings: settings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "Ship now.")
        XCTAssertEqual(result.semanticEditingOutcome, .edited)
    }

    func testDeadlineFinalizedRunIsDegradedEvenWhenEveryChunkGenerated() async throws {
        let service = ScriptedV5SemanticService(
            .deadlineFinalized(formatted: "Ship now.")
        )
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: service)
        let outcome = try await pipeline.process(
            transcript("Okay, ship now."),
            settings: settings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "Ship now.")
        XCTAssertEqual(
            result.semanticEditingOutcome,
            .degraded(.partialChunkFailure)
        )
        XCTAssertEqual(
            result.semanticEditingDiagnostics.baselineReason,
            "ops.deadlineFinalized"
        )
    }

    func testPipelineRejectsVerifiedASRWithoutCurrentChunkOwnership() async throws {
        let service = ScriptedV5SemanticService(.unownedVerifiedASR)
        let pipeline = TranscriptProcessingPipeline(semanticEditingService: service)
        let outcome = try await pipeline.process(
            transcript("run reblancing now"),
            settings: settings(),
            purpose: .dictation
        )
        let result = try XCTUnwrap(outcome.transcript)

        XCTAssertEqual(result.finalText, "run reblancing now")
        XCTAssertTrue(result.semanticEditingDiagnostics.rejected.contains {
            $0.code == "asr.invalidOwnership"
        })
        XCTAssertTrue(result.semanticEditingDiagnostics.selectedASROperationIDs.isEmpty)
    }

    func testChunkOutcomeNormalizesMissingAndNegativeTiming() {
        let missing = SemanticEditingChunkOutcome(
            index: 0,
            attemptCount: 0,
            acceptedOperationIDs: [],
            diagnosticCodes: [],
            usedBaseline: true
        )
        let negative = SemanticEditingChunkOutcome(
            index: 1,
            attemptCount: 1,
            acceptedOperationIDs: [],
            diagnosticCodes: [],
            usedBaseline: false,
            elapsedMilliseconds: -7
        )

        XCTAssertEqual(missing.elapsedMilliseconds, 0)
        XCTAssertEqual(negative.elapsedMilliseconds, 0)
    }

    func testRunStateBaselineAndRepartitionedSlotsHaveTiming() async throws {
        let requestID = UUID()
        let state = SemanticEditRunState(
            requestID: requestID,
            fallbackText: "first second"
        )
        let installed = await state.installBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [("first second", "")]
        )
        XCTAssertTrue(installed)
        let repartitioned = await state.replaceUnattemptedBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [("first", " "), ("second", "")]
        )
        XCTAssertTrue(repartitioned)

        let received = await state.snapshot(requestID: requestID)
        let snapshot = try XCTUnwrap(received)
        XCTAssertEqual(snapshot.chunkOutcomes.count, 2)
        XCTAssertTrue(snapshot.chunkOutcomes.allSatisfy {
            $0.elapsedMilliseconds == 0
                && $0.diagnosticCodes == ["ops.unattemptedBaseline"]
        })
    }

    func testRunStateDeadlineSnapshotHasTimingForUnattemptedSlots() async throws {
        let requestID = UUID()
        let state = SemanticEditRunState(
            requestID: requestID,
            fallbackText: "first second"
        )
        let installed = await state.installBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [("first", " "), ("second", "")]
        )
        XCTAssertTrue(installed)

        let received = await state.snapshot(
            requestID: requestID,
            finalize: true
        )
        let snapshot = try XCTUnwrap(received)
        XCTAssertEqual(snapshot.chunkOutcomes.count, 2)
        XCTAssertTrue(snapshot.chunkOutcomes.allSatisfy {
            $0.elapsedMilliseconds == 0
        })
    }

    func testRunStatePreservesCompletedChunksAndRejectsLateWrites() async throws {
        let requestID = UUID()
        let state = SemanticEditRunState(
            requestID: requestID,
            fallbackText: "first second"
        )
        let installed = await state.installBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [("first", " "), ("second", "")]
        )
        XCTAssertTrue(installed)
        let completed = SemanticEditingChunkContribution(
            selectedOptionalOperationIDs: ["optional-1"],
            selectorOptionalOperationIDs: ["optional-1", "selector-only"],
            verifierOptionalOperationIDs: ["optional-1", "verifier-only"],
            optionalVerificationRejections: [
                SemanticOptionalVerificationRejection(
                    operationID: "selector-only",
                    reasonCode: "ops.optionalVerifierRejected",
                    chunkIndex: 0
                ),
                SemanticOptionalVerificationRejection(
                    operationID: "verifier-only",
                    reasonCode: "ops.optionalVerifierOnlyAcceptance",
                    chunkIndex: 0
                ),
            ],
            contextualASRProposals: [],
            formattedText: "First!",
            usedBaseline: false
        )
        let outcome = SemanticEditingChunkOutcome(
            index: 0,
            attemptCount: 1,
            acceptedOperationIDs: ["optional-1"],
            diagnosticCodes: [],
            usedBaseline: false,
            elapsedMilliseconds: 27
        )
        let replaced = await state.replace(
            requestID: requestID,
            index: 0,
            contribution: completed,
            outcome: outcome
        )
        XCTAssertTrue(replaced)
        let finalSnapshot = await state.snapshot(
            requestID: requestID,
            finalize: true
        )
        let final = try XCTUnwrap(finalSnapshot)
        XCTAssertEqual(final.assembledText, "First! second")
        XCTAssertEqual(final.selectedOptionalOperationIDs, ["optional-1"])
        XCTAssertEqual(
            final.selectorOptionalOperationIDs,
            ["optional-1", "selector-only"]
        )
        XCTAssertEqual(
            final.verifierOptionalOperationIDs,
            ["optional-1", "verifier-only"]
        )
        XCTAssertEqual(final.optionalVerificationRejections.count, 2)
        XCTAssertEqual(final.chunkOutcomes[0].elapsedMilliseconds, 27)
        XCTAssertTrue(final.chunkOutcomes[1].usedBaseline)
        XCTAssertEqual(final.chunkOutcomes[1].elapsedMilliseconds, 0)
        let lateReplace = await state.replace(
            requestID: requestID,
            index: 1,
            contribution: completed,
            outcome: SemanticEditingChunkOutcome(
                index: 1,
                attemptCount: 1,
                acceptedOperationIDs: [],
                diagnosticCodes: [],
                usedBaseline: false
            )
        )
        XCTAssertFalse(lateReplace)
        let duplicateFinalization = await state.snapshot(
            requestID: requestID,
            finalize: true
        )
        XCTAssertNil(duplicateFinalization)
    }

    func testRunStateReportsBaselineWhenFinalizedBeforeChunkInstallation() async throws {
        let requestID = UUID()
        let state = SemanticEditRunState(
            requestID: requestID,
            fallbackText: "Mandatory baseline"
        )

        let received = await state.snapshot(
            requestID: requestID,
            finalize: true
        )
        let snapshot = try XCTUnwrap(received)

        XCTAssertEqual(snapshot.assembledText, "Mandatory baseline")
        XCTAssertEqual(snapshot.chunkOutcomes.count, 1)
        XCTAssertTrue(snapshot.chunkOutcomes[0].usedBaseline)
        XCTAssertEqual(snapshot.chunkOutcomes[0].elapsedMilliseconds, 0)
        XCTAssertEqual(
            snapshot.chunkOutcomes[0].baselineReason,
            "ops.preinstallBaselineFallback"
        )
    }

    func testRunStateKeepsIncrementalVerifiedASRAndRejectsItAfterDeadlineFinalization() async throws {
        let requestID = UUID()
        let sourceSnapshot = TranscriptSnapshot("kat")
        let state = SemanticEditRunState(
            requestID: requestID,
            fallbackText: sourceSnapshot.text
        )
        let installed = await state.installBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [(sourceSnapshot.text, "")]
        )
        XCTAssertTrue(installed)
        let ownership = ContextualASRProposalOwnership(
            snapshotID: sourceSnapshot.id,
            chunkIndex: 0,
            sourceRange: NSRange(
                location: 0,
                length: (sourceSnapshot.text as NSString).length
            )
        )
        let verified = ContextualASRProposal(
            sourceAtomIDs: [0],
            replacementTokens: ["cat"],
            verifierAccepted: true,
            ownership: ownership
        )
        let appended = await state.appendVerifiedASRDecision(
            requestID: requestID,
            index: 0,
            proposal: verified
        )
        XCTAssertTrue(appended)

        let received = await state.snapshot(
            requestID: requestID,
            finalize: true
        )
        let finalized = try XCTUnwrap(received)
        XCTAssertEqual(finalized.verifiedASRProposals, [verified])
        XCTAssertTrue(finalized.chunkOutcomes[0].usedBaseline)

        let late = ContextualASRProposal(
            sourceAtomIDs: [0],
            replacementTokens: ["hat"],
            verifierAccepted: true,
            ownership: ownership
        )
        let acceptedLate = await state.appendVerifiedASRDecision(
            requestID: requestID,
            index: 0,
            proposal: late
        )
        XCTAssertFalse(acceptedLate)
    }

    func testRunStateAllowsPromptPreflightRechunkOnlyBeforeWorkStarts() async throws {
        let requestID = UUID()
        let state = SemanticEditRunState(
            requestID: requestID,
            fallbackText: "first second"
        )
        let installed = await state.installBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [("first second", "")]
        )
        XCTAssertTrue(installed)
        let repartitioned = await state.replaceUnattemptedBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [("first", " "), ("second", "")]
        )
        XCTAssertTrue(repartitioned)
        let completed = SemanticEditingChunkContribution(
            selectedOptionalOperationIDs: [],
            contextualASRProposals: [],
            formattedText: "First",
            usedBaseline: false
        )
        let replaced = await state.replace(
            requestID: requestID,
            index: 0,
            contribution: completed,
            outcome: SemanticEditingChunkOutcome(
                index: 0,
                attemptCount: 1,
                acceptedOperationIDs: [],
                diagnosticCodes: [],
                usedBaseline: false
            )
        )
        XCTAssertTrue(replaced)
        let lateRepartition = await state.replaceUnattemptedBaselines(
            requestID: requestID,
            leadingSeparator: "",
            chunks: [("first second", "")]
        )
        XCTAssertFalse(lateRepartition)

        let received = await state.snapshot(requestID: requestID)
        let snapshot = try XCTUnwrap(received)
        XCTAssertEqual(snapshot.assembledText, "First second")
        XCTAssertEqual(snapshot.chunkOutcomes.count, 2)
    }

    func testRetryKeepsFirstValidSemanticSelectionAndFirstFormattingTie() {
        let first = SemanticPlanAttempt(
            selectedIDs: ["first-operation"],
            proposals: [],
            formattedText: "First formatting.",
            diagnosticCodes: ["ops.unknownID"],
            isValid: true,
            requiresRetry: true
        )
        let second = SemanticPlanAttempt(
            selectedIDs: ["second-operation"],
            proposals: [],
            formattedText: "Second formatting.",
            diagnosticCodes: [],
            isValid: true,
            requiresRetry: false
        )

        let resolution = SemanticRetryResolver().resolve(
            first: first,
            second: second,
            fallbackText: "Baseline."
        )

        XCTAssertEqual(resolution.chosenAttempt, 1)
        XCTAssertEqual(
            resolution.attempt.selectedIDs,
            ["first-operation"]
        )
        XCTAssertEqual(resolution.attempt.formattedText, "First formatting.")
        XCTAssertTrue(resolution.attempt.diagnosticCodes.contains("ops.retried"))
        XCTAssertTrue(resolution.attempt.diagnosticCodes.contains(
            "ops.retrySelectionDisagreement"
        ))
    }

    func testRetryFormattingTieKeepsFirstSemanticSelection() {
        let first = SemanticPlanAttempt(
            selectedIDs: ["first-operation"],
            proposals: [],
            formattedText: "First formatting.",
            diagnosticCodes: ["format.unsafeGap"],
            isValid: true,
            requiresRetry: true
        )
        let second = SemanticPlanAttempt(
            selectedIDs: ["second-operation"],
            proposals: [],
            formattedText: "Second formatting.",
            diagnosticCodes: ["format.lexicalAtomMismatch"],
            isValid: true,
            requiresRetry: false
        )

        let resolution = SemanticRetryResolver().resolve(
            first: first,
            second: second,
            fallbackText: "Baseline."
        )

        XCTAssertEqual(resolution.chosenAttempt, 1)
        XCTAssertEqual(
            resolution.attempt.selectedIDs,
            ["first-operation"]
        )
        XCTAssertEqual(resolution.attempt.formattedText, "First formatting.")
    }

    func testChunkRetryPolicyRetriesEveryRetryableAttemptWhenDeadlineAllows() {
        let safeFirst = SemanticPlanAttempt(
            selectedIDs: ["optional-operation"],
            proposals: [],
            formattedText: "Safe host-sanitized formatting.",
            diagnosticCodes: ["format.lexicalAtomMismatch"],
            isValid: true,
            requiresRetry: true
        )
        let malformedFirst = SemanticPlanAttempt(
            selectedIDs: [],
            proposals: [],
            formattedText: "Baseline.",
            diagnosticCodes: ["ops.malformedStructuredOutput"],
            isValid: false,
            requiresRetry: true
        )
        let completeFirst = SemanticPlanAttempt(
            selectedIDs: [],
            proposals: [],
            formattedText: "Baseline.",
            diagnosticCodes: [],
            isValid: true,
            requiresRetry: false
        )

        XCTAssertTrue(SemanticChunkRetryPolicy.shouldRetry(
            safeFirst,
            deadlineAllowsRetry: true
        ))
        XCTAssertFalse(SemanticChunkRetryPolicy.shouldRetry(
            safeFirst,
            deadlineAllowsRetry: false
        ))
        XCTAssertTrue(SemanticChunkRetryPolicy.shouldRetry(
            malformedFirst,
            deadlineAllowsRetry: true
        ))
        XCTAssertFalse(SemanticChunkRetryPolicy.shouldRetry(
            completeFirst,
            deadlineAllowsRetry: true
        ))
    }

    func testRetryMergedSelectionsAreFilteredThroughSourceLedger() {
        let source = "Okay, so proceed."
        let snapshot = TranscriptSnapshot(source)
        let firstRange = (source as NSString).range(of: "Okay, ")
        let overlappingRange = (source as NSString).range(of: "Okay, so ")
        let first = SourceEditOperation(
            snapshotID: snapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: firstRange,
            expectedSource: "Okay, ",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "okay"),
            atomIndices: snapshot.atomIndices(intersecting: firstRange)
        )
        let overlapping = SourceEditOperation(
            snapshotID: snapshot.id,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: overlappingRange,
            expectedSource: "Okay, so ",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "so"),
            atomIndices: snapshot.atomIndices(intersecting: overlappingRange)
        )

        let result = SemanticHostSelectionValidator.validate(
            selectedIDs: ["o1", "o2"],
            operationsByID: ["o1": first, "o2": overlapping],
            mandatoryOperations: [],
            derivedOperations: [],
            snapshot: snapshot
        )

        XCTAssertEqual(result.selectedIDs, ["o1"])
        XCTAssertEqual(result.diagnosticCodes, ["ops.overlap"])
    }

    func testSelectionOnlyRecoveryFiltersIDsAndKeepsHostFormattingWithoutASR() {
        let attempt = SemanticSelectionRecoveryValidator.attempt(
            generatedIDs: ["known", "unknown", "known"],
            suppliedIDs: ["known"],
            hostFormattedText: "Host-applied baseline."
        )

        XCTAssertEqual(attempt.selectedIDs, ["known"])
        XCTAssertTrue(attempt.proposals.isEmpty)
        XCTAssertEqual(attempt.formattedText, "Host-applied baseline.")
        XCTAssertTrue(attempt.isValid)
        XCTAssertFalse(attempt.requiresRetry)
        XCTAssertTrue(attempt.diagnosticCodes.contains(
            "ops.retrySelectionOnlyRecovery"
        ))
        XCTAssertTrue(attempt.diagnosticCodes.contains("ops.unknownID"))
        XCTAssertTrue(attempt.diagnosticCodes.contains("ops.duplicateID"))
    }

    func testRetryVetoesConflictingASRSpanButKeepsIndependentRepair() {
        let first = SemanticPlanAttempt(
            selectedIDs: [],
            proposals: [ContextualASRProposal(
                sourceAtomIDs: [2],
                replacementTokens: ["rebalancing"]
            )],
            formattedText: "First formatting.",
            diagnosticCodes: ["ops.invalidASRShape"],
            isValid: true,
            requiresRetry: true
        )
        let second = SemanticPlanAttempt(
            selectedIDs: [],
            proposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [2],
                    replacementTokens: ["re-balancing"]
                ),
                ContextualASRProposal(
                    sourceAtomIDs: [3],
                    replacementTokens: ["service"]
                ),
            ],
            formattedText: "Second formatting.",
            diagnosticCodes: [],
            isValid: true,
            requiresRetry: false
        )

        let resolution = SemanticRetryResolver().resolve(
            first: first,
            second: second,
            fallbackText: "Baseline."
        )

        XCTAssertEqual(resolution.chosenAttempt, 1)
        XCTAssertEqual(resolution.attempt.proposals.count, 1)
        XCTAssertEqual(resolution.attempt.proposals[0].sourceAtomIDs, [3])
        XCTAssertTrue(resolution.attempt.diagnosticCodes.contains(
            "ops.retryASRConflictVeto"
        ))
    }

    func testRetryVetoesPartiallyOverlappingASREffects() {
        let first = SemanticPlanAttempt(
            selectedIDs: [],
            proposals: [ContextualASRProposal(
                sourceAtomIDs: [10, 11],
                replacementTokens: ["cache", "layer"]
            )],
            formattedText: "First formatting.",
            diagnosticCodes: [],
            isValid: true,
            requiresRetry: true
        )
        let second = SemanticPlanAttempt(
            selectedIDs: [],
            proposals: [
                ContextualASRProposal(
                    sourceAtomIDs: [11],
                    replacementTokens: ["later"]
                ),
                ContextualASRProposal(
                    sourceAtomIDs: [12],
                    replacementTokens: ["service"]
                ),
            ],
            formattedText: "Second formatting.",
            diagnosticCodes: [],
            isValid: true,
            requiresRetry: false
        )

        let resolution = SemanticRetryResolver().resolve(
            first: first,
            second: second,
            fallbackText: "Baseline."
        )

        XCTAssertEqual(resolution.attempt.proposals.map(\.sourceAtomIDs), [[12]])
        XCTAssertTrue(resolution.attempt.diagnosticCodes.contains(
            "ops.retryASRConflictVeto"
        ))
    }

    func testRetryUsesBaselineWithoutChosenAttemptWhenBothAttemptsFail() {
        let first = SemanticPlanAttempt(
            selectedIDs: ["stale-first"],
            proposals: [],
            formattedText: "Unsafe first.",
            diagnosticCodes: ["ops.malformedStructuredOutput"],
            isValid: false,
            requiresRetry: true
        )
        let second = SemanticPlanAttempt(
            selectedIDs: ["stale-second"],
            proposals: [],
            formattedText: "Unsafe second.",
            diagnosticCodes: ["ops.retryMalformedStructuredOutput"],
            isValid: false,
            requiresRetry: false
        )

        let resolution = SemanticRetryResolver().resolve(
            first: first,
            second: second,
            fallbackText: "Mandatory baseline."
        )

        XCTAssertNil(resolution.chosenAttempt)
        XCTAssertFalse(resolution.attempt.isValid)
        XCTAssertTrue(resolution.attempt.selectedIDs.isEmpty)
        XCTAssertEqual(resolution.attempt.formattedText, "Mandatory baseline.")
    }

    func testCompletionGatePreservesLiteralGlossaryHesitation() {
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: "um",
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: ["um"]
        )

        let result = validator.apply(
            GeneratedSemanticPlan(),
            to: preparation,
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: ["um"],
            tokenEvidence: []
        )

        XCTAssertEqual(result.text, "um")
        XCTAssertTrue(result.diagnostics.residualRequiredOperationIDs.isEmpty)
    }

    func testSemanticRequestDefaultsToV4AndProtectsGlossaryInImplicitSnapshot() {
        let request = SemanticEditingRequest(
            text: "um",
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: ["um"]
        )

        XCTAssertEqual(request.pipelineVersion, SemanticEditingPipelineVersion.v4)
        XCTAssertTrue(request.snapshot.protectedSpans.contains {
            $0.literal == "um"
        })
    }

    func testV5RequestDetectsExplicitSnapshotPipelineIdentityMismatch() {
        let source = "Um, continue."
        let request = SemanticEditingRequest(
            text: source,
            locale: Locale(identifier: "en-US"),
            removeFillerWords: true,
            snapshot: TranscriptSnapshot(
                source,
                identityPipelineVersion: SemanticEditingPipelineVersion.v4
            ),
            pipelineVersion: SemanticEditingPipelineVersion.v5
        )

        XCTAssertFalse(request.snapshotIdentityMatchesPipeline)
    }

    func testCompletionGateRetainsRejectedMandatoryOperationIdentity() {
        let validator = SourceFirstSemanticPlanValidator()
        let original = validator.prepare(
            text: "Um, continue.",
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: []
        )
        let staleRequired = SourceEditOperation(
            transportAliasID: "required-stale-snapshot",
            snapshotID: "stale-snapshot",
            kind: .mandatoryHesitation,
            disposition: .mandatory,
            sourceRange: NSRange(location: 0, length: 2),
            expectedSource: "Um",
            replacement: "",
            evidence: .exactHesitation(canonical: "um"),
            atomIndices: [0]
        )
        let preparation = SourceFirstPreparation(
            snapshot: original.snapshot,
            candidates: original.candidates,
            mandatoryOperations: [staleRequired],
            optionalOperations: original.optionalOperations,
            derivedOperations: original.derivedOperations,
            baseline: original.baseline
        )

        let result = validator.apply(
            GeneratedSemanticPlan(),
            to: preparation,
            mode: .general,
            locale: Locale(identifier: "en"),
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )

        XCTAssertTrue(result.diagnostics.residualRequiredOperationIDs.contains(
            "required-stale-snapshot"
        ))
        XCTAssertTrue(result.diagnostics.rejectedOperationRecords.contains {
            $0.operationID == "required-stale-snapshot"
        })
    }

    private func transcript(_ text: String) -> EngineTranscript {
        EngineTranscript(
            text: text,
            detectedSpeech: true,
            outputLanguageCode: "en",
            localeProvenance: .explicit
        )
    }

    private func settings() -> Settings {
        var settings = Settings()
        settings.selectedLanguage = "en"
        settings.showTimestamps = false
        settings.removeFillerWords = true
        settings.semanticEditingEnabled = true
        settings.semanticEditingMode = .general
        settings.semanticEditingPipelineVersion = .v5
        return settings
    }
}
