import Foundation

enum TranscriptionPurpose: Sendable, Equatable {
    case dictation
    case fileImport
}

enum TranscriptionProcessingStage: Sendable, Equatable {
    case idle
    case transcribing
    case deterministicCleanup
    case semanticEditing
    case validating
}

enum SemanticEditingUnavailableReason: Sendable, Equatable {
    case requiresMacOS26
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unsupportedLocale
    case unsupportedProfileLocale
    case unknownLanguage
    case unknown

    var description: String {
        switch self {
        case .requiresMacOS26:
            return "Requires macOS 26 or later"
        case .deviceNotEligible:
            return "This Mac does not support Apple Intelligence"
        case .appleIntelligenceNotEnabled:
            return "Apple Intelligence is not enabled"
        case .modelNotReady:
            return "The on-device language model is not ready"
        case .unsupportedLocale:
            return "The selected language is not supported"
        case .unsupportedProfileLocale:
            return "This editing profile is currently available for English"
        case .unknownLanguage:
            return "The transcript language cannot be determined"
        case .unknown:
            return "The on-device language model is unavailable"
        }
    }
}

enum SemanticEditingAvailability: Sendable, Equatable {
    case available
    case unavailable(SemanticEditingUnavailableReason)
}

enum SemanticEditingOutcome: Sendable, Equatable {
    case disabled
    case notEligible(SemanticEditingUnavailableReason?)
    case edited
    case sanitized(SemanticEditingSanitizationSummary)
    /// The source was already clean after every required source operation ran.
    case unchangedClean
    /// Retained for decoding recordings made before prompt-v5-ops. New work
    /// must never report this ambiguous outcome.
    case unchanged
    case degraded(SemanticEditingDegradedReason)
    case fallback(SemanticEditingFallbackReason)
}

enum SemanticEditingDegradedReason: String, Sendable, Equatable, Codable {
    case residualWork
    case partialChunkFailure
    case baselineOnly
}

struct SemanticEditingSanitizationSummary: Sendable, Equatable {
    let revertedChangeCount: Int
    let reasons: [TranscriptEditValidationError]
    let preservedOriginal: Bool
}

enum SemanticEditingFallbackReason: Sendable, Equatable {
    case unavailable
    case unsupportedProfileLocale
    case oversized
    case deadlineExceeded
    case generationFailed
    case validationFailed(TranscriptEditValidationError)

    var logCode: String {
        switch self {
        case .unavailable: return "unavailable"
        case .unsupportedProfileLocale: return "unsupportedProfileLocale"
        case .oversized: return "oversized"
        case .deadlineExceeded: return "deadlineExceeded"
        case .generationFailed: return "generationFailed"
        case .validationFailed(let reason): return "validationFailed.\(reason.logCode)"
        }
    }

    var userDescription: String {
        switch self {
        case .unavailable: return "editor unavailable"
        case .unsupportedProfileLocale: return "profile unavailable for this language"
        case .oversized: return "transcript too long"
        case .deadlineExceeded: return "editing timed out"
        case .generationFailed: return "editor generation failed"
        case .validationFailed(let reason): return reason.description
        }
    }
}

struct SemanticEditingRequest: Sendable {
    let text: String
    let snapshot: TranscriptSnapshot
    let locale: Locale
    let removeFillerWords: Bool
    let mode: SemanticEditingMode
    let glossaryTerms: [String]
    let timeoutSeconds: TimeInterval
    let mandatoryOperations: [SourceEditOperation]
    let optionalOperations: [SourceEditOperation]
    let derivedOperations: [SourceEditOperation]
    let tokenEvidence: [EngineTranscriptTokenEvidence]
    let pipelineVersion: String
    let metadata: SemanticEditingRequestMetadata

    init(
        text: String,
        locale: Locale,
        removeFillerWords: Bool,
        mode: SemanticEditingMode = .general,
        glossaryTerms: [String] = [],
        timeoutSeconds: TimeInterval = 45,
        snapshot: TranscriptSnapshot? = nil,
        mandatoryOperations: [SourceEditOperation] = [],
        optionalOperations: [SourceEditOperation] = [],
        derivedOperations: [SourceEditOperation] = [],
        tokenEvidence: [EngineTranscriptTokenEvidence] = [],
        pipelineVersion: String = SemanticEditingPipelineVersion.v4,
        metadata: SemanticEditingRequestMetadata = SemanticEditingRequestMetadata()
    ) {
        self.text = text
        self.snapshot = snapshot ?? TranscriptSnapshot(
            text,
            glossaryTerms: glossaryTerms,
            identityPipelineVersion: pipelineVersion
        )
        self.locale = locale
        self.removeFillerWords = removeFillerWords
        self.mode = mode
        self.glossaryTerms = glossaryTerms
        self.timeoutSeconds = timeoutSeconds
        self.mandatoryOperations = mandatoryOperations
        self.optionalOperations = optionalOperations
        self.derivedOperations = derivedOperations
        self.tokenEvidence = tokenEvidence
        self.pipelineVersion = pipelineVersion
        self.metadata = metadata
    }

    /// Every immutable source region that chunking must keep intact. This is
    /// intentionally derived from the request snapshot instead of rerunning a
    /// narrower protected-span detector in the model adapter.
    var sourceFirstAtomicRanges: [NSRange] {
        let operations = mandatoryOperations + optionalOperations + derivedOperations
        let bundled = Dictionary(grouping: operations.compactMap { operation in
            operation.bundleID.map { ($0, operation.sourceRange) }
        }, by: \.0).values.compactMap { members -> NSRange? in
            let ranges = members.map(\.1)
            guard let first = ranges.first else { return nil }
            return ranges.dropFirst().reduce(first, NSUnionRange)
        }
        return snapshot.protectedSpans.map(\.range)
            + operations.filter { $0.bundleID == nil }.map(\.sourceRange)
            + bundled
    }

    var snapshotIdentityMatchesPipeline: Bool {
        snapshot.identityPipelineVersion == pipelineVersion
    }
}

enum SemanticEditingPipelineVersion {
    /// Full-text generation plus bounded restoration. Retained for one
    /// release as the explicit production rollback path after the v5 rollout.
    static let v4 = "prompt-v4-rewrite"
    static let v5 = "prompt-v5-ops"
}

enum SemanticEditingPromptRevision {
    /// Source-position anchored selection plus an independent, mode-aware
    /// preservation verifier. Version separately from the pipeline contract
    /// so persisted runs identify the exact on-device prompt behavior.
    static let v5OperationSelector = "prompt-v5-ops-selector-3.7.0"
}

enum SemanticEditingPipelineSelection: String, Sendable, Codable, Equatable {
    case v4 = "prompt-v4-rewrite"
    /// Deliver v4 immediately, then evaluate v5 in the background and retain
    /// only a private hash/count evidence record.
    case v5Shadow = "prompt-v5-ops-shadow"
    case v5 = "prompt-v5-ops"

    /// v5 is the production default under an explicit exact-output gate
    /// waiver. An explicitly persisted v4 value remains the rollback path.
    static let productionDefault: Self = .v5

    static func storedValue(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? productionDefault
    }
}

struct SemanticEditingRequestMetadata: Sendable, Equatable {
    let requestID: UUID
    let purpose: TranscriptionPurpose
    let engineIdentifier: String?
    let createdAt: Date

    init(
        requestID: UUID = UUID(),
        purpose: TranscriptionPurpose = .dictation,
        engineIdentifier: String? = nil,
        createdAt: Date = Date()
    ) {
        self.requestID = requestID
        self.purpose = purpose
        self.engineIdentifier = engineIdentifier
        self.createdAt = createdAt
    }
}

struct ContextualASRProposalOwnership: Sendable, Equatable {
    let snapshotID: String
    let chunkIndex: Int
    let sourceRange: NSRange

    func owns(
        sourceAtomIDs: [Int],
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.id == snapshotID,
              let first = sourceAtomIDs.first,
              let last = sourceAtomIDs.last,
              sourceAtomIDs == sourceAtomIDs.sorted(),
              zip(sourceAtomIDs, sourceAtomIDs.dropFirst()).allSatisfy({
                  $1 == $0 + 1
              }),
              snapshot.atoms.indices.contains(first),
              snapshot.atoms.indices.contains(last),
              let atomRange = snapshot.range(covering: first..<(last + 1)) else {
            return false
        }
        return sourceRange.location <= atomRange.location
            && NSMaxRange(atomRange) <= NSMaxRange(sourceRange)
    }
}

struct ContextualASRProposal: Sendable, Equatable {
    let sourceAtomIDs: [Int]
    let replacementTokens: [String]
    let rationale: String
    /// Contextual repairs are not eligible until a distinct verification pass
    /// has independently accepted the exact span and replacement.
    let verifierAccepted: Bool
    /// Transport-side decision recorded before final deterministic
    /// application. Nil means the ordinary verifier accept/reject path.
    let decisionCode: String?
    /// Host-generated provenance. Production proposals are scoped to exactly
    /// one source chunk; direct validator fixtures may omit it.
    let ownership: ContextualASRProposalOwnership?

    init(
        sourceAtomIDs: [Int],
        replacementTokens: [String],
        rationale: String = "",
        verifierAccepted: Bool = false,
        decisionCode: String? = nil,
        ownership: ContextualASRProposalOwnership? = nil
    ) {
        self.sourceAtomIDs = sourceAtomIDs
        self.replacementTokens = replacementTokens
        self.rationale = rationale
        self.verifierAccepted = verifierAccepted
        self.decisionCode = decisionCode
        self.ownership = ownership
    }
}

struct SemanticEditingChunkOutcome: Sendable, Equatable, Codable {
    let index: Int
    let attemptCount: Int
    let acceptedOperationIDs: [String]
    let diagnosticCodes: [String]
    let usedBaseline: Bool
    let chosenAttempt: Int?
    let baselineReason: String?
    let elapsedMilliseconds: Int?

    init(
        index: Int,
        attemptCount: Int,
        acceptedOperationIDs: [String],
        diagnosticCodes: [String],
        usedBaseline: Bool,
        chosenAttempt: Int? = nil,
        baselineReason: String? = nil,
        elapsedMilliseconds: Int? = nil
    ) {
        self.index = index
        self.attemptCount = attemptCount
        self.acceptedOperationIDs = acceptedOperationIDs
        self.diagnosticCodes = diagnosticCodes
        self.usedBaseline = usedBaseline
        self.chosenAttempt = chosenAttempt
        self.baselineReason = baselineReason
        // Runtime diagnostics require a timing value for every chunk,
        // including baseline slots that never reach model generation. Keep
        // the field optional so synthesized decoding remains compatible with
        // legacy persisted diagnostics that did not record it.
        self.elapsedMilliseconds = max(0, elapsedMilliseconds ?? 0)
    }
}

struct GeneratedSemanticPlan: Sendable, Equatable {
    /// Host-validated IDs chosen by the primary semantic selector.
    let selectorOptionalOperationIDs: [String]
    /// Host-validated IDs independently accepted by the deletion verifier.
    /// Nil means no independent verifier result was supplied and therefore
    /// fails closed. An empty array is a completed verifier rejection of all
    /// candidates.
    let verifierOptionalOperationIDs: [String]?
    /// The authoritative optional set. The validator recomputes this
    /// intersection and never trusts this transport field to broaden edits.
    let selectedOptionalOperationIDs: [String]
    let optionalVerificationRejections: [SemanticOptionalVerificationRejection]
    /// Privacy-safe, per-effect selector/verifier decisions. These records
    /// contain no transcript surfaces, replacements, or source ranges.
    let optionalDecisionTraces: [SemanticOptionalDecisionTrace]
    let contextualASRProposals: [ContextualASRProposal]
    /// A punctuation/whitespace-only view of the text after selected source
    /// operations. It never has authority over lexical content.
    let formattedText: String?
    let chunkOutcomes: [SemanticEditingChunkOutcome]

    init(
        selectedOptionalOperationIDs: [String] = [],
        selectorOptionalOperationIDs: [String]? = nil,
        verifierOptionalOperationIDs: [String]? = nil,
        optionalVerificationRejections: [SemanticOptionalVerificationRejection] = [],
        optionalDecisionTraces: [SemanticOptionalDecisionTrace] = [],
        contextualASRProposals: [ContextualASRProposal] = [],
        formattedText: String? = nil,
        chunkOutcomes: [SemanticEditingChunkOutcome] = []
    ) {
        self.selectorOptionalOperationIDs = selectorOptionalOperationIDs
            ?? selectedOptionalOperationIDs
        self.verifierOptionalOperationIDs = verifierOptionalOperationIDs
        self.selectedOptionalOperationIDs = selectedOptionalOperationIDs
        self.optionalVerificationRejections = optionalVerificationRejections
        self.optionalDecisionTraces = optionalDecisionTraces
        self.contextualASRProposals = contextualASRProposals
        self.formattedText = formattedText
        self.chunkOutcomes = chunkOutcomes
    }
}

/// Privacy-safe evidence trace for one host-bound optional-edit decision.
/// `evidenceAtomIDHash` is derived exclusively from integer atom IDs; it is
/// never derived from atom surfaces or other transcript content.
struct SemanticOptionalDecisionTrace: Sendable, Equatable, Codable {
    let operationID: String
    let roleCode: String
    let evidenceCode: String
    let hostTierCode: String
    let retryReasonCode: String?
    let evidenceAtomIDHash: String

    func retrying(for reasonCode: String) -> Self {
        Self(
            operationID: operationID,
            roleCode: roleCode,
            evidenceCode: evidenceCode,
            hostTierCode: hostTierCode,
            retryReasonCode: reasonCode,
            evidenceAtomIDHash: evidenceAtomIDHash
        )
    }
}

struct SemanticOptionalVerificationRejection: Sendable, Equatable, Codable {
    let operationID: String
    let reasonCode: String
    let chunkIndex: Int?

    init(operationID: String, reasonCode: String, chunkIndex: Int? = nil) {
        self.operationID = operationID
        self.reasonCode = reasonCode
        self.chunkIndex = chunkIndex
    }
}

struct SemanticOptionalVerificationResolution: Sendable, Equatable {
    let selectorIDs: [String]
    let verifierIDs: [String]
    let appliedIDs: [String]
    let rejections: [SemanticOptionalVerificationRejection]
    let diagnosticCodes: [String]
}

/// Pure fail-closed reconciliation for independently generated optional edit
/// decisions. A malformed verifier response invalidates its entire chunk;
/// ordinary selector/verifier disagreement preserves only the disputed edit.
struct SemanticOptionalDeletionVerifier: Sendable {
    static func resolve(
        suppliedIDs: [String],
        selectorIDs: [String],
        verifierIDs: [String]?,
        staleSuppliedIDs: Set<String> = [],
        verifierFailureCode: String? = nil,
        chunkIndex: Int? = nil
    ) -> SemanticOptionalVerificationResolution {
        let suppliedSet = Set(suppliedIDs)
        var diagnostics: [String] = []

        let selector = filteredUnique(
            selectorIDs,
            supplied: suppliedSet,
            unknownCode: "ops.unknownID",
            duplicateCode: "ops.duplicateID",
            diagnostics: &diagnostics
        )

        let failureCode: String?
        let verifier: [String]
        if let verifierFailureCode {
            failureCode = verifierFailureCode
            verifier = []
            appendUnique(verifierFailureCode, to: &diagnostics)
        } else if !staleSuppliedIDs.isEmpty {
            failureCode = "ops.optionalVerifierStaleCandidate"
            verifier = []
            appendUnique("ops.optionalVerifierStaleCandidate", to: &diagnostics)
        } else if let verifierIDs {
            var verifierDiagnostics: [String] = []
            let filteredVerifier = filteredUnique(
                verifierIDs,
                supplied: suppliedSet,
                unknownCode: "ops.optionalVerifierUnknownID",
                duplicateCode: "ops.optionalVerifierDuplicateID",
                diagnostics: &verifierDiagnostics
            )
            if verifierDiagnostics.isEmpty {
                failureCode = nil
                verifier = filteredVerifier
            } else {
                failureCode = "ops.optionalVerifierInvalidResponse"
                verifier = []
                verifierDiagnostics.forEach { appendUnique($0, to: &diagnostics) }
                appendUnique("ops.optionalVerifierInvalidResponse", to: &diagnostics)
            }
        } else {
            failureCode = "ops.optionalVerifierMalformedResponse"
            verifier = []
            appendUnique("ops.optionalVerifierMalformedResponse", to: &diagnostics)
        }

        let selectorSet = Set(selector)
        let verifierSet = Set(verifier)
        let applied = failureCode == nil
            ? suppliedIDs.filter { selectorSet.contains($0) && verifierSet.contains($0) }
            : []
        let appliedSet = Set(applied)
        let rejections = suppliedIDs.compactMap { id -> SemanticOptionalVerificationRejection? in
            guard !appliedSet.contains(id) else { return nil }
            let reason: String
            if let failureCode {
                reason = failureCode
            } else if selectorSet.contains(id) {
                reason = "ops.optionalVerifierRejected"
            } else if verifierSet.contains(id) {
                reason = "ops.optionalVerifierOnlyAcceptance"
            } else {
                reason = "ops.optionalNotJointlyAccepted"
            }
            return SemanticOptionalVerificationRejection(
                operationID: id,
                reasonCode: reason,
                chunkIndex: chunkIndex
            )
        }
        for rejection in rejections {
            appendUnique(rejection.reasonCode, to: &diagnostics)
        }
        return SemanticOptionalVerificationResolution(
            selectorIDs: selector,
            verifierIDs: verifier,
            appliedIDs: applied,
            rejections: rejections,
            diagnosticCodes: diagnostics
        )
    }

    static func staleCandidateIDs(
        operationsByID: [String: SourceEditOperation],
        snapshot: TranscriptSnapshot
    ) -> Set<String> {
        Set(operationsByID.compactMap { alias, operation in
            guard operation.snapshotID == snapshot.id,
                  operation.snapshotSourceSHA256.map({
                      $0 == snapshot.sourceSHA256
                  }) ?? true,
                  operation.snapshotGlossarySHA256.map({
                      $0 == snapshot.effectGlossarySHA256
                  }) ?? true,
                  operation.sourceRange.location >= 0,
                  operation.sourceRange.length >= 0,
                  NSMaxRange(operation.sourceRange)
                    <= (snapshot.text as NSString).length,
                  snapshot.text(in: operation.sourceRange) == operation.expectedSource
            else { return alias }
            return nil
        })
    }

    private static func filteredUnique(
        _ ids: [String],
        supplied: Set<String>,
        unknownCode: String,
        duplicateCode: String,
        diagnostics: inout [String]
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in ids {
            guard supplied.contains(id) else {
                appendUnique(unknownCode, to: &diagnostics)
                continue
            }
            guard seen.insert(id).inserted else {
                appendUnique(duplicateCode, to: &diagnostics)
                continue
            }
            result.append(id)
        }
        return result
    }

    private static func appendUnique(_ code: String, to values: inout [String]) {
        if !values.contains(code) { values.append(code) }
    }
}

/// One structurally validated model attempt. Retry resolution may merge its
/// independently valid operation fields with another attempt; formatting is
/// still selected from one coherent attempt.
struct SemanticPlanAttempt: Sendable, Equatable {
    let selectedIDs: [String]
    let proposals: [ContextualASRProposal]
    let formattedText: String
    let diagnosticCodes: [String]
    let isValid: Bool
    let requiresRetry: Bool
}

struct SemanticChunkRetryPolicy: Sendable {
    static func shouldRetry(
        _ attempt: SemanticPlanAttempt,
        deadlineAllowsRetry: Bool
    ) -> Bool {
        attempt.requiresRetry && deadlineAllowsRetry
    }
}

struct SemanticHostSelectionValidation: Sendable, Equatable {
    let selectedIDs: [String]
    let diagnosticCodes: [String]
}

/// Revalidates the model's selected transport aliases against the immutable
/// source ledger. This is intentionally run after retry merging: two attempts
/// can each be valid in isolation while their union overlaps or activates an
/// invalid dependent operation.
struct SemanticHostSelectionValidator: Sendable {
    static func validate(
        selectedIDs: [String],
        operationsByID: [String: SourceEditOperation],
        mandatoryOperations: [SourceEditOperation],
        derivedOperations: [SourceEditOperation],
        snapshot: TranscriptSnapshot
    ) -> SemanticHostSelectionValidation {
        var diagnostics: [String] = []
        var seenAliases = Set<String>()
        var selected: [(alias: String, operation: SourceEditOperation)] = []
        for alias in selectedIDs {
            guard seenAliases.insert(alias).inserted else {
                appendUnique("ops.duplicateID", to: &diagnostics)
                continue
            }
            guard let operation = operationsByID[alias] else {
                appendUnique("ops.unknownID", to: &diagnostics)
                continue
            }
            selected.append((alias, operation))
        }

        let selectedParentIDs = Set(selected.map { $0.operation.operationID })
        let mandatoryIDs = Set(mandatoryOperations.map(\.id))
        let selectedPrimaries = selected.map { $0.operation }
        let activatedDerived = derivedOperations.filter {
            shouldActivateDerivedOperation(
                $0,
                parentIDs: selectedParentIDs,
                selectedPrimaries: selectedPrimaries,
                availablePrimaries: Array(operationsByID.values),
                snapshot: snapshot,
                excludedOperationIDs: mandatoryIDs
            )
        }
        let validation = SourceEditLedger(snapshot: snapshot).validate(
            mandatoryOperations + selectedPrimaries + activatedDerived
        )
        let acceptedOperationIDs = Set(validation.accepted.map(\.id))
        for rejection in validation.rejected {
            appendUnique(diagnosticCode(for: rejection.reason), to: &diagnostics)
        }

        return SemanticHostSelectionValidation(
            selectedIDs: selected.compactMap {
                acceptedOperationIDs.contains($0.operation.id) ? $0.alias : nil
            },
            diagnosticCodes: diagnostics
        )
    }

    private static func appendUnique(_ code: String, to values: inout [String]) {
        if !values.contains(code) { values.append(code) }
    }

    private static func diagnosticCode(for error: SourceEditLedgerError) -> String {
        switch error {
        case .outOfBounds: return "ops.outOfBounds"
        case .staleSnapshot: return "ops.staleSnapshot"
        case .duplicateID: return "ops.duplicateID"
        case .protectedIntersection: return "ops.protectedIntersection"
        case .sourceMismatch: return "ops.sourceMismatch"
        case .overlappingOperation: return "ops.overlap"
        case .inactiveDependent: return "ops.inactiveDependent"
        }
    }
}

struct SemanticSelectionRecoveryValidator: Sendable {
    static func attempt(
        generatedIDs: [String],
        suppliedIDs: Set<String>,
        hostFormattedText: String
    ) -> SemanticPlanAttempt {
        var seen = Set<String>()
        var selected: [String] = []
        var diagnostics = ["ops.retrySelectionOnlyRecovery"]
        for id in generatedIDs {
            guard suppliedIDs.contains(id) else {
                diagnostics.append("ops.unknownID")
                continue
            }
            guard seen.insert(id).inserted else {
                diagnostics.append("ops.duplicateID")
                continue
            }
            selected.append(id)
        }
        return SemanticPlanAttempt(
            selectedIDs: selected,
            proposals: [],
            formattedText: hostFormattedText,
            diagnosticCodes: diagnostics,
            isValid: true,
            requiresRetry: false
        )
    }
}

struct SemanticRetryResolution: Sendable, Equatable {
    let attempt: SemanticPlanAttempt
    /// One-based attempt index, or nil when neither attempt was usable.
    let chosenAttempt: Int?
}

/// Preserves the first valid semantic selection across a retry while merging
/// non-conflicting ASR proposals. A retry requested for formatting or envelope
/// recovery must not broaden the lexical edit set merely because the model
/// returned a different valid selection. Formatting remains coherent by
/// selecting the attempt with the fewest formatting-specific diagnostics;
/// equal-quality ties keep the first.
struct SemanticRetryResolver: Sendable {
    func resolve(
        first: SemanticPlanAttempt,
        second: SemanticPlanAttempt,
        fallbackText: String
    ) -> SemanticRetryResolution {
        let candidates = [(index: 1, attempt: first), (index: 2, attempt: second)]
            .filter { $0.attempt.isValid }
        guard let formattingWinner = candidates.min(by: { lhs, rhs in
            let leftCount = formattingDiagnosticCount(lhs.attempt)
            let rightCount = formattingDiagnosticCount(rhs.attempt)
            if leftCount != rightCount { return leftCount < rightCount }
            return lhs.index < rhs.index
        }) else {
            return SemanticRetryResolution(
                attempt: SemanticPlanAttempt(
                    selectedIDs: [],
                    proposals: [],
                    formattedText: fallbackText,
                    diagnosticCodes: combinedDiagnostics(
                        first.diagnosticCodes,
                        second.diagnosticCodes,
                        additional: ["ops.retried"]
                    ),
                    isValid: false,
                    requiresRetry: false
                ),
                chosenAttempt: nil
            )
        }

        let validAttempts = candidates.map(\.attempt)
        let allProposals = validAttempts.flatMap(\.proposals)
        let conflictingProposalKeys = conflictingASRProposalKeys(allProposals)
        var seenProposalKeys = Set<String>()
        let proposals = allProposals.filter { proposal in
            guard !conflictingProposalKeys.contains(proposalKey(proposal)) else {
                return false
            }
            return seenProposalKeys.insert(proposalKey(proposal)).inserted
        }
        let semanticWinner = candidates.min { $0.index < $1.index }!
        let selectedIDs = semanticWinner.attempt.selectedIDs
        var additional = ["ops.retried"]
        if first.isValid, second.isValid,
           first.selectedIDs != second.selectedIDs {
            additional.append("ops.retrySelectionDisagreement")
        }
        if !conflictingProposalKeys.isEmpty {
            additional.append("ops.retryASRConflictVeto")
        }
        let resolved = SemanticPlanAttempt(
            selectedIDs: selectedIDs,
            proposals: proposals,
            formattedText: formattingWinner.attempt.formattedText,
            diagnosticCodes: combinedDiagnostics(
                first.diagnosticCodes,
                second.diagnosticCodes,
                additional: additional
            ),
            isValid: true,
            requiresRetry: false
        )
        return SemanticRetryResolution(
            attempt: resolved,
            chosenAttempt: formattingWinner.index
        )
    }

    private func formattingDiagnosticCount(_ attempt: SemanticPlanAttempt) -> Int {
        attempt.diagnosticCodes.filter {
            $0.hasPrefix("format.")
                || $0 == "ops.invalidFormattingContext"
                || $0 == "ops.truncatedFormatting"
        }.count
    }

    private func conflictingASRProposalKeys(
        _ proposals: [ContextualASRProposal]
    ) -> Set<String> {
        var conflicts = Set<String>()
        for leftIndex in proposals.indices {
            for rightIndex in proposals.indices where rightIndex > leftIndex {
                let left = proposals[leftIndex]
                let right = proposals[rightIndex]
                guard proposalKey(left) != proposalKey(right),
                      !Set(left.sourceAtomIDs).isDisjoint(
                        with: Set(right.sourceAtomIDs)
                      ) else { continue }
                conflicts.insert(proposalKey(left))
                conflicts.insert(proposalKey(right))
            }
        }
        return conflicts
    }

    private func spanKey(_ sourceAtomIDs: [Int]) -> String {
        sourceAtomIDs.map(String.init).joined(separator: ",")
    }

    private func proposalKey(_ proposal: ContextualASRProposal) -> String {
        spanKey(proposal.sourceAtomIDs) + "\u{1f}"
            + proposal.replacementTokens.joined(separator: "\u{1e}")
    }

    private func combinedDiagnostics(
        _ first: [String],
        _ second: [String],
        additional: [String]
    ) -> [String] {
        Array(Set(first + second + additional)).sorted()
    }
}

/// Normalizes one model chunk before document-level aggregation. A chunk that
/// reports baseline fallback has no model authority, even if a malformed
/// attempt happened to contain otherwise recognizable IDs or proposals.
struct SemanticEditingChunkContribution: Sendable, Equatable {
    let selectorOptionalOperationIDs: [String]
    let verifierOptionalOperationIDs: [String]
    let selectedOptionalOperationIDs: [String]
    let optionalVerificationRejections: [SemanticOptionalVerificationRejection]
    let optionalDecisionTraces: [SemanticOptionalDecisionTrace]
    let contextualASRProposals: [ContextualASRProposal]
    let formattedText: String?

    init(
        selectedOptionalOperationIDs: [String],
        selectorOptionalOperationIDs: [String]? = nil,
        verifierOptionalOperationIDs: [String]? = nil,
        optionalVerificationRejections: [SemanticOptionalVerificationRejection] = [],
        optionalDecisionTraces: [SemanticOptionalDecisionTrace] = [],
        contextualASRProposals: [ContextualASRProposal],
        formattedText: String?,
        usedBaseline: Bool
    ) {
        if usedBaseline {
            self.selectorOptionalOperationIDs = selectorOptionalOperationIDs ?? []
            self.verifierOptionalOperationIDs = verifierOptionalOperationIDs ?? []
            self.selectedOptionalOperationIDs = []
            self.optionalVerificationRejections = optionalVerificationRejections
            self.optionalDecisionTraces = optionalDecisionTraces
            self.contextualASRProposals = []
            self.formattedText = nil
        } else {
            self.selectorOptionalOperationIDs = selectorOptionalOperationIDs
                ?? selectedOptionalOperationIDs
            self.verifierOptionalOperationIDs = verifierOptionalOperationIDs
                ?? selectedOptionalOperationIDs
            self.selectedOptionalOperationIDs = selectedOptionalOperationIDs
            self.optionalVerificationRejections = optionalVerificationRejections
            self.optionalDecisionTraces = optionalDecisionTraces
            self.contextualASRProposals = contextualASRProposals
            self.formattedText = formattedText
        }
    }
}

struct SemanticEditRunSlot: Sendable, Equatable {
    let index: Int
    let baselineText: String
    let separatorAfter: String
    var contribution: SemanticEditingChunkContribution
    var outcome: SemanticEditingChunkOutcome
}

struct SemanticEditRunSnapshot: Sendable, Equatable {
    let requestID: UUID
    let assembledText: String
    let selectorOptionalOperationIDs: [String]
    let verifierOptionalOperationIDs: [String]
    let selectedOptionalOperationIDs: [String]
    let optionalVerificationRejections: [SemanticOptionalVerificationRejection]
    let optionalDecisionTraces: [SemanticOptionalDecisionTrace]
    let verifiedASRProposals: [ContextualASRProposal]
    let chunkOutcomes: [SemanticEditingChunkOutcome]
}

/// Request-bound partial-result ledger. Baseline slots are installed before
/// generation, validated chunks replace them atomically, and finalization is
/// absorbing so a late non-cooperative model task cannot mutate delivered text.
actor SemanticEditRunState {
    private let requestID: UUID
    private let fallbackText: String
    private var leadingSeparator = ""
    private var slots: [SemanticEditRunSlot] = []
    private var isInstalled = false
    private var isFinalized = false

    init(requestID: UUID, fallbackText: String) {
        self.requestID = requestID
        self.fallbackText = fallbackText
    }

    @discardableResult
    func installBaselines(
        requestID: UUID,
        leadingSeparator: String,
        chunks: [(source: String, separatorAfter: String)]
    ) -> Bool {
        guard requestID == self.requestID, !isFinalized, !isInstalled else {
            return false
        }
        self.leadingSeparator = leadingSeparator
        self.slots = chunks.enumerated().map { index, chunk in
            SemanticEditRunSlot(
                index: index,
                baselineText: chunk.source,
                separatorAfter: chunk.separatorAfter,
                contribution: SemanticEditingChunkContribution(
                    selectedOptionalOperationIDs: [],
                    contextualASRProposals: [],
                    formattedText: nil,
                    usedBaseline: true
                ),
                outcome: SemanticEditingChunkOutcome(
                    index: index,
                    attemptCount: 0,
                    acceptedOperationIDs: [],
                    diagnosticCodes: ["ops.unattemptedBaseline"],
                    usedBaseline: true,
                    elapsedMilliseconds: 0
                )
            )
        }
        isInstalled = true
        return true
    }

    /// Repartitions baseline slots only while every slot is still the original
    /// unattempted baseline. This lets prompt-budget preflight choose smaller
    /// chunks without ever discarding generated or verified work.
    @discardableResult
    func replaceUnattemptedBaselines(
        requestID: UUID,
        leadingSeparator: String,
        chunks: [(source: String, separatorAfter: String)]
    ) -> Bool {
        guard requestID == self.requestID, !isFinalized, isInstalled,
              slots.allSatisfy({ slot in
                  slot.outcome.attemptCount == 0
                      && slot.outcome.usedBaseline
                      && slot.contribution.selectedOptionalOperationIDs.isEmpty
                      && slot.contribution.selectorOptionalOperationIDs.isEmpty
                      && slot.contribution.verifierOptionalOperationIDs.isEmpty
                      && slot.contribution.contextualASRProposals.isEmpty
                      && slot.contribution.formattedText == nil
              }) else {
            return false
        }
        self.leadingSeparator = leadingSeparator
        self.slots = chunks.enumerated().map { index, chunk in
            SemanticEditRunSlot(
                index: index,
                baselineText: chunk.source,
                separatorAfter: chunk.separatorAfter,
                contribution: SemanticEditingChunkContribution(
                    selectedOptionalOperationIDs: [],
                    contextualASRProposals: [],
                    formattedText: nil,
                    usedBaseline: true
                ),
                outcome: SemanticEditingChunkOutcome(
                    index: index,
                    attemptCount: 0,
                    acceptedOperationIDs: [],
                    diagnosticCodes: ["ops.unattemptedBaseline"],
                    usedBaseline: true,
                    elapsedMilliseconds: 0
                )
            )
        }
        return true
    }

    @discardableResult
    func replace(
        requestID: UUID,
        index: Int,
        contribution: SemanticEditingChunkContribution,
        outcome: SemanticEditingChunkOutcome
    ) -> Bool {
        guard requestID == self.requestID, !isFinalized,
              slots.indices.contains(index), outcome.index == index else {
            return false
        }
        slots[index].contribution = contribution
        slots[index].outcome = outcome
        return true
    }

    /// Persists one independently verified ASR decision without waiting for
    /// the rest of the verifier batch. This is intentionally additive: a
    /// deadline may finalize the run after any decision, and late decisions
    /// are rejected by the absorbing finalization guard.
    @discardableResult
    func appendVerifiedASRDecision(
        requestID: UUID,
        index: Int,
        proposal: ContextualASRProposal
    ) -> Bool {
        guard requestID == self.requestID, !isFinalized,
              slots.indices.contains(index),
              proposal.ownership?.chunkIndex == index else {
            return false
        }
        let existing = slots[index].contribution
        let isDuplicate = existing.contextualASRProposals.contains {
            $0.sourceAtomIDs == proposal.sourceAtomIDs
                && $0.replacementTokens == proposal.replacementTokens
        }
        guard !isDuplicate else { return true }
        slots[index].contribution = SemanticEditingChunkContribution(
            selectedOptionalOperationIDs: existing.selectedOptionalOperationIDs,
            selectorOptionalOperationIDs: existing.selectorOptionalOperationIDs,
            verifierOptionalOperationIDs: existing.verifierOptionalOperationIDs,
            optionalVerificationRejections: existing.optionalVerificationRejections,
            optionalDecisionTraces: existing.optionalDecisionTraces,
            contextualASRProposals: existing.contextualASRProposals + [proposal],
            formattedText: existing.formattedText,
            usedBaseline: false
        )
        return true
    }

    func snapshot(requestID: UUID, finalize: Bool = false) -> SemanticEditRunSnapshot? {
        guard requestID == self.requestID, !isFinalized else { return nil }
        if finalize { isFinalized = true }
        guard isInstalled else {
            return SemanticEditRunSnapshot(
                requestID: requestID,
                assembledText: fallbackText,
                selectorOptionalOperationIDs: [],
                verifierOptionalOperationIDs: [],
                selectedOptionalOperationIDs: [],
                optionalVerificationRejections: [],
                optionalDecisionTraces: [],
                verifiedASRProposals: [],
                chunkOutcomes: [SemanticEditingChunkOutcome(
                    index: 0,
                    attemptCount: 0,
                    acceptedOperationIDs: [],
                    diagnosticCodes: ["ops.preinstallBaselineFallback"],
                    usedBaseline: true,
                    baselineReason: "ops.preinstallBaselineFallback",
                    elapsedMilliseconds: 0
                )]
            )
        }
        let text = slots.reduce(into: leadingSeparator) { result, slot in
            result += slot.contribution.formattedText ?? slot.baselineText
            result += slot.separatorAfter
        }
        return SemanticEditRunSnapshot(
            requestID: requestID,
            assembledText: text,
            selectorOptionalOperationIDs: slots.flatMap {
                $0.contribution.selectorOptionalOperationIDs
            },
            verifierOptionalOperationIDs: slots.flatMap {
                $0.contribution.verifierOptionalOperationIDs
            },
            selectedOptionalOperationIDs: slots.flatMap {
                $0.contribution.selectedOptionalOperationIDs
            },
            optionalVerificationRejections: slots.flatMap {
                $0.contribution.optionalVerificationRejections
            },
            optionalDecisionTraces: slots.flatMap {
                $0.contribution.optionalDecisionTraces
            },
            verifiedASRProposals: slots.flatMap {
                $0.contribution.contextualASRProposals
            },
            chunkOutcomes: slots.map(\.outcome)
        )
    }
}

struct SemanticEditingDiagnosticDetail: Sendable, Equatable, Codable {
    let code: String
    let operationID: String?
    let chunkIndex: Int?
    let detail: String?
}

struct SemanticEditingTokenEvidenceSummary: Sendable, Equatable, Codable {
    let tokenCount: Int
    let tokensWithAlternatives: Int
    let meanConfidence: Float?
}

struct SemanticEditingASRProposalRecord: Sendable, Equatable, Codable {
    let sourceAtomIDs: [Int]
    let replacementTokens: [String]
    let verifierAccepted: Bool
    let accepted: Bool
    let decisionCode: String
    let operationID: String?
    let canonicalEffectID: String?
    let snapshotID: String?
    let utf16Location: Int?
    let utf16Length: Int?
    let expectedSource: String?
    let replacement: String?
    let operationKind: String?
    let evidenceCategory: String?
    let evidenceValue: String?
    let evidenceRationale: String?
    let evidenceConfidence: Float?
    let ownershipSnapshotID: String?
    let ownershipChunkIndex: Int?
    let ownershipUTF16Location: Int?
    let ownershipUTF16Length: Int?

    init(
        sourceAtomIDs: [Int],
        replacementTokens: [String],
        verifierAccepted: Bool,
        accepted: Bool,
        decisionCode: String,
        operationID: String? = nil,
        canonicalEffectID: String? = nil,
        snapshotID: String? = nil,
        utf16Location: Int? = nil,
        utf16Length: Int? = nil,
        expectedSource: String? = nil,
        replacement: String? = nil,
        operationKind: String? = nil,
        evidenceCategory: String? = nil,
        evidenceValue: String? = nil,
        evidenceRationale: String? = nil,
        evidenceConfidence: Float? = nil,
        ownershipSnapshotID: String? = nil,
        ownershipChunkIndex: Int? = nil,
        ownershipUTF16Location: Int? = nil,
        ownershipUTF16Length: Int? = nil
    ) {
        self.sourceAtomIDs = sourceAtomIDs
        self.replacementTokens = replacementTokens
        self.verifierAccepted = verifierAccepted
        self.accepted = accepted
        self.decisionCode = decisionCode
        self.operationID = operationID
        self.canonicalEffectID = canonicalEffectID
        self.snapshotID = snapshotID
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.expectedSource = expectedSource
        self.replacement = replacement
        self.operationKind = operationKind
        self.evidenceCategory = evidenceCategory
        self.evidenceValue = evidenceValue
        self.evidenceRationale = evidenceRationale
        self.evidenceConfidence = evidenceConfidence
        self.ownershipSnapshotID = ownershipSnapshotID
        self.ownershipChunkIndex = ownershipChunkIndex
        self.ownershipUTF16Location = ownershipUTF16Location
        self.ownershipUTF16Length = ownershipUTF16Length
    }
}

struct SemanticEditingDiagnostics: Sendable, Equatable, Codable {
    var schemaVersion: Int = 8
    var runID: String? = nil
    var requestSnapshot: SemanticEditingSnapshotRecord? = nil
    var appliedOperationIDs: [String] = []
    var selectorSemanticOperationIDs: [String] = []
    var verifierSemanticOperationIDs: [String] = []
    var intersectedSemanticOperationIDs: [String] = []
    var appliedSemanticOperationIDs: [String] = []
    var selectedSemanticOperationIDs: [String] = []
    var selectedASROperationIDs: [String] = []
    var appliedOperationRecords: [SemanticEditingOperationRecord] = []
    var rejectedOperationRecords: [SemanticEditingOperationRecord] = []
    var rejected: [SemanticEditingDiagnosticDetail] = []
    var optionalDecisionTraces: [SemanticOptionalDecisionTrace] = []
    var residualRequiredOperationIDs: [String] = []
    var retryCount: Int = 0
    var chunkOutcomes: [SemanticEditingChunkOutcome] = []
    var tokenEvidenceCount: Int = 0
    var elapsedMilliseconds: Int = 0
    var tokenEvidenceSummary: SemanticEditingTokenEvidenceSummary? = nil
    var phaseTimingsMilliseconds: [String: Int] = [:]
    var baselineReason: String? = nil
    var asrProposalRecords: [SemanticEditingASRProposalRecord] = []
    var formattingGapRecords: [SemanticEditingFormattingGapRecord] = []

    init(
        appliedOperationIDs: [String] = [],
        selectorSemanticOperationIDs: [String] = [],
        verifierSemanticOperationIDs: [String] = [],
        intersectedSemanticOperationIDs: [String] = [],
        appliedSemanticOperationIDs: [String] = [],
        selectedSemanticOperationIDs: [String] = [],
        selectedASROperationIDs: [String] = [],
        appliedOperationRecords: [SemanticEditingOperationRecord] = [],
        rejectedOperationRecords: [SemanticEditingOperationRecord] = [],
        rejected: [SemanticEditingDiagnosticDetail] = [],
        optionalDecisionTraces: [SemanticOptionalDecisionTrace] = [],
        residualRequiredOperationIDs: [String] = [],
        retryCount: Int = 0,
        chunkOutcomes: [SemanticEditingChunkOutcome] = [],
        tokenEvidenceCount: Int = 0,
        elapsedMilliseconds: Int = 0,
        schemaVersion: Int = 8,
        runID: String? = nil,
        requestSnapshot: SemanticEditingSnapshotRecord? = nil,
        tokenEvidenceSummary: SemanticEditingTokenEvidenceSummary? = nil,
        phaseTimingsMilliseconds: [String: Int] = [:],
        baselineReason: String? = nil,
        asrProposalRecords: [SemanticEditingASRProposalRecord] = [],
        formattingGapRecords: [SemanticEditingFormattingGapRecord] = []
    ) {
        self.schemaVersion = schemaVersion
        self.runID = runID
        self.requestSnapshot = requestSnapshot
        self.appliedOperationIDs = appliedOperationIDs
        self.selectorSemanticOperationIDs = selectorSemanticOperationIDs
        self.verifierSemanticOperationIDs = verifierSemanticOperationIDs
        self.intersectedSemanticOperationIDs = intersectedSemanticOperationIDs
        self.appliedSemanticOperationIDs = appliedSemanticOperationIDs
        self.selectedSemanticOperationIDs = selectedSemanticOperationIDs
        self.selectedASROperationIDs = selectedASROperationIDs
        self.appliedOperationRecords = appliedOperationRecords
        self.rejectedOperationRecords = rejectedOperationRecords
        self.rejected = rejected
        self.optionalDecisionTraces = optionalDecisionTraces
        self.residualRequiredOperationIDs = residualRequiredOperationIDs
        self.retryCount = retryCount
        self.chunkOutcomes = chunkOutcomes
        self.tokenEvidenceCount = tokenEvidenceCount
        self.elapsedMilliseconds = elapsedMilliseconds
        self.tokenEvidenceSummary = tokenEvidenceSummary
        self.phaseTimingsMilliseconds = phaseTimingsMilliseconds
        self.baselineReason = baselineReason
        self.asrProposalRecords = asrProposalRecords
        self.formattingGapRecords = formattingGapRecords
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case runID
        case requestSnapshot
        case appliedOperationIDs
        case selectorSemanticOperationIDs
        case verifierSemanticOperationIDs
        case intersectedSemanticOperationIDs
        case appliedSemanticOperationIDs
        case selectedSemanticOperationIDs
        case selectedASROperationIDs
        case appliedOperationRecords
        case rejectedOperationRecords
        case rejected
        case optionalDecisionTraces
        case residualRequiredOperationIDs
        case retryCount
        case chunkOutcomes
        case tokenEvidenceCount
        case elapsedMilliseconds
        case tokenEvidenceSummary
        case phaseTimingsMilliseconds
        case baselineReason
        case asrProposalRecords
        case formattingGapRecords
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        runID = try values.decodeIfPresent(String.self, forKey: .runID)
        requestSnapshot = try values.decodeIfPresent(
            SemanticEditingSnapshotRecord.self,
            forKey: .requestSnapshot
        )
        appliedOperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .appliedOperationIDs
        ) ?? []
        selectedSemanticOperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .selectedSemanticOperationIDs
        ) ?? []
        selectorSemanticOperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .selectorSemanticOperationIDs
        ) ?? selectedSemanticOperationIDs
        verifierSemanticOperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .verifierSemanticOperationIDs
        ) ?? selectedSemanticOperationIDs
        intersectedSemanticOperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .intersectedSemanticOperationIDs
        ) ?? selectedSemanticOperationIDs
        appliedSemanticOperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .appliedSemanticOperationIDs
        ) ?? selectedSemanticOperationIDs
        selectedASROperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .selectedASROperationIDs
        ) ?? []
        appliedOperationRecords = try values.decodeIfPresent(
            [SemanticEditingOperationRecord].self,
            forKey: .appliedOperationRecords
        ) ?? []
        rejectedOperationRecords = try values.decodeIfPresent(
            [SemanticEditingOperationRecord].self,
            forKey: .rejectedOperationRecords
        ) ?? []
        rejected = try values.decodeIfPresent(
            [SemanticEditingDiagnosticDetail].self, forKey: .rejected
        ) ?? []
        optionalDecisionTraces = try values.decodeIfPresent(
            [SemanticOptionalDecisionTrace].self,
            forKey: .optionalDecisionTraces
        ) ?? []
        residualRequiredOperationIDs = try values.decodeIfPresent(
            [String].self, forKey: .residualRequiredOperationIDs
        ) ?? []
        retryCount = try values.decodeIfPresent(Int.self, forKey: .retryCount) ?? 0
        chunkOutcomes = try values.decodeIfPresent(
            [SemanticEditingChunkOutcome].self, forKey: .chunkOutcomes
        ) ?? []
        tokenEvidenceCount = try values.decodeIfPresent(
            Int.self, forKey: .tokenEvidenceCount
        ) ?? 0
        elapsedMilliseconds = try values.decodeIfPresent(
            Int.self, forKey: .elapsedMilliseconds
        ) ?? 0
        tokenEvidenceSummary = try values.decodeIfPresent(
            SemanticEditingTokenEvidenceSummary.self,
            forKey: .tokenEvidenceSummary
        )
        phaseTimingsMilliseconds = try values.decodeIfPresent(
            [String: Int].self,
            forKey: .phaseTimingsMilliseconds
        ) ?? [:]
        baselineReason = try values.decodeIfPresent(String.self, forKey: .baselineReason)
        asrProposalRecords = try values.decodeIfPresent(
            [SemanticEditingASRProposalRecord].self,
            forKey: .asrProposalRecords
        ) ?? []
        formattingGapRecords = try values.decodeIfPresent(
            [SemanticEditingFormattingGapRecord].self,
            forKey: .formattingGapRecords
        ) ?? []
    }

    var appliedCount: Int { appliedOperationIDs.count }
    var rejectedCount: Int { rejected.count }
    var residualCount: Int { residualRequiredOperationIDs.count }

    var reasonCodes: [String] {
        rejected.map(\.code)
            + residualRequiredOperationIDs.map { _ in "ops.residualRequired" }
            + chunkOutcomes.flatMap(\.diagnosticCodes)
    }

    /// Replays accepted lexical/ASR operations and safe formatting gaps from
    /// the persisted immutable snapshot. Returns nil rather than guessing when
    /// any identity, range, source anchor, or formatting base hash is stale.
    func replayedFinalText() -> String? {
        guard let requestSnapshot, requestSnapshot.isReplayComplete else {
            return nil
        }
        let source = NSMutableString(string: requestSnapshot.text)
        let sourceRecords = appliedOperationRecords.sorted {
            $0.utf16Location > $1.utf16Location
        }
        var previousRange: NSRange?
        for record in sourceRecords {
            let range = NSRange(
                location: record.utf16Location,
                length: record.utf16Length
            )
            guard record.snapshotID == requestSnapshot.snapshotID,
                  range.location >= 0, range.length >= 0,
                  NSMaxRange(range) <= source.length,
                  source.substring(with: range) == record.expectedSource else {
                return nil
            }
            if let previousRange,
               NSIntersectionRange(previousRange, range).length > 0 {
                return nil
            }
            previousRange = range
            source.replaceCharacters(in: range, with: record.replacement)
        }

        let sourceEditedText = source as String
        let formattingBaseHash = SourceStableIdentity.rawSHA256(sourceEditedText)
        let acceptedFormatting = formattingGapRecords.filter(\.accepted).sorted {
            $0.utf16Location > $1.utf16Location
        }
        let formatted = NSMutableString(string: sourceEditedText)
        previousRange = nil
        for record in acceptedFormatting {
            let range = NSRange(
                location: record.utf16Location,
                length: record.utf16Length
            )
            guard record.baseTextSHA256 == formattingBaseHash,
                  range.location >= 0, range.length >= 0,
                  NSMaxRange(range) <= formatted.length,
                  formatted.substring(with: range) == record.expectedGap else {
                return nil
            }
            if let previousRange,
               NSIntersectionRange(previousRange, range).length > 0 {
                return nil
            }
            previousRange = range
            formatted.replaceCharacters(in: range, with: record.proposedGap)
        }
        return formatted as String
    }
}

/// Centralized persistence encoder. Diagnostics are never silently replaced
/// by SQL NULL: non-finite confidence is normalized and diagnosed, while an
/// unexpected encoding failure yields a small decodable failure record. If
/// even that cannot be encoded, the recording transaction fails explicitly.
enum SemanticEditingDiagnosticsPersistence {
    static func encode(_ diagnostics: SemanticEditingDiagnostics) throws -> Data {
        let encoder = JSONEncoder()
        do {
            return try encoder.encode(normalized(diagnostics))
        } catch {
            let fallback = SemanticEditingDiagnostics(
                appliedOperationIDs: diagnostics.appliedOperationIDs,
                selectorSemanticOperationIDs: diagnostics.selectorSemanticOperationIDs,
                verifierSemanticOperationIDs: diagnostics.verifierSemanticOperationIDs,
                intersectedSemanticOperationIDs: diagnostics.intersectedSemanticOperationIDs,
                appliedSemanticOperationIDs: diagnostics.appliedSemanticOperationIDs,
                selectedSemanticOperationIDs: diagnostics.selectedSemanticOperationIDs,
                selectedASROperationIDs: diagnostics.selectedASROperationIDs,
                rejected: [SemanticEditingDiagnosticDetail(
                    code: "diagnostics.encodingFallback",
                    operationID: nil,
                    chunkIndex: nil,
                    detail: fallbackDetail(for: error, diagnostics: diagnostics)
                )],
                optionalDecisionTraces: diagnostics.optionalDecisionTraces,
                residualRequiredOperationIDs: diagnostics.residualRequiredOperationIDs,
                retryCount: diagnostics.retryCount,
                chunkOutcomes: diagnostics.chunkOutcomes,
                tokenEvidenceCount: diagnostics.tokenEvidenceCount,
                elapsedMilliseconds: diagnostics.elapsedMilliseconds,
                schemaVersion: max(8, diagnostics.schemaVersion),
                runID: diagnostics.runID,
                phaseTimingsMilliseconds: diagnostics.phaseTimingsMilliseconds,
                baselineReason: "diagnostics.encodingFallback"
            )
            return try encoder.encode(fallback)
        }
    }

    /// Encoding errors can include the rejected value in their description.
    /// Persist only the error class and coding-key path plus hashes/counts that
    /// are already safe diagnostic identity; never persist `String(error)`.
    private static func fallbackDetail(
        for error: Error,
        diagnostics: SemanticEditingDiagnostics
    ) -> String {
        let classification: String
        if case EncodingError.invalidValue(_, let context) = error {
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            classification = path.isEmpty
                ? "invalidValue"
                : "invalidValue@\(path)"
        } else {
            classification = "unknownEncodingError"
        }
        return [
            "failure=\(classification)",
            "originalSchema=\(diagnostics.schemaVersion)",
            "snapshotID=\(diagnostics.requestSnapshot?.snapshotID ?? "none")",
            "applied=\(diagnostics.appliedOperationIDs.count)",
            "selectorSemantic=\(diagnostics.selectorSemanticOperationIDs.count)",
            "verifierSemantic=\(diagnostics.verifierSemanticOperationIDs.count)",
            "intersectedSemantic=\(diagnostics.intersectedSemanticOperationIDs.count)",
            "appliedSemantic=\(diagnostics.appliedSemanticOperationIDs.count)",
            "selectedSemantic=\(diagnostics.selectedSemanticOperationIDs.count)",
            "selectedASR=\(diagnostics.selectedASROperationIDs.count)",
            "asrRecords=\(diagnostics.asrProposalRecords.count)",
            "formattingRecords=\(diagnostics.formattingGapRecords.count)",
            "retries=\(diagnostics.retryCount)"
        ].joined(separator: ";")
    }

    private static func normalized(
        _ diagnostics: SemanticEditingDiagnostics
    ) -> SemanticEditingDiagnostics {
        var result = diagnostics
        var removedNonFiniteConfidence = false
        if let summary = result.tokenEvidenceSummary,
           let confidence = summary.meanConfidence,
           !confidence.isFinite {
            result.tokenEvidenceSummary = SemanticEditingTokenEvidenceSummary(
                tokenCount: summary.tokenCount,
                tokensWithAlternatives: summary.tokensWithAlternatives,
                meanConfidence: nil
            )
            removedNonFiniteConfidence = true
        }
        result.asrProposalRecords = result.asrProposalRecords.map { record in
            let confidence = record.evidenceConfidence
            guard confidence?.isFinite == false else { return record }
            removedNonFiniteConfidence = true
            return SemanticEditingASRProposalRecord(
                sourceAtomIDs: record.sourceAtomIDs,
                replacementTokens: record.replacementTokens,
                verifierAccepted: record.verifierAccepted,
                accepted: record.accepted,
                decisionCode: record.decisionCode,
                operationID: record.operationID,
                canonicalEffectID: record.canonicalEffectID,
                snapshotID: record.snapshotID,
                utf16Location: record.utf16Location,
                utf16Length: record.utf16Length,
                expectedSource: record.expectedSource,
                replacement: record.replacement,
                operationKind: record.operationKind,
                evidenceCategory: record.evidenceCategory,
                evidenceValue: record.evidenceValue,
                evidenceRationale: record.evidenceRationale,
                evidenceConfidence: nil,
                ownershipSnapshotID: record.ownershipSnapshotID,
                ownershipChunkIndex: record.ownershipChunkIndex,
                ownershipUTF16Location: record.ownershipUTF16Location,
                ownershipUTF16Length: record.ownershipUTF16Length
            )
        }
        if removedNonFiniteConfidence,
           !result.rejected.contains(where: {
               $0.code == "diagnostics.nonFiniteConfidence"
           }) {
            result.rejected.append(SemanticEditingDiagnosticDetail(
                code: "diagnostics.nonFiniteConfidence",
                operationID: nil,
                chunkIndex: nil,
                detail: nil
            ))
        }
        return result
    }
}

struct SemanticEditingResponse: Sendable, Equatable {
    /// Candidate text after decoding the model-output transport envelope.
    let text: String
    /// The last raw model candidate, retained for local diagnostics.
    let rawText: String
    let transportDiagnosticCodes: [String]
    let validationPlan: SemanticEditingValidationPlan?
    let semanticPlan: GeneratedSemanticPlan?
    let engineIdentifier: String?
    let modelIdentifier: String?

    init(
        text: String,
        rawText: String? = nil,
        transportDiagnosticCodes: [String] = [],
        validationPlan: SemanticEditingValidationPlan? = nil,
        semanticPlan: GeneratedSemanticPlan? = nil,
        engineIdentifier: String? = nil,
        modelIdentifier: String? = nil
    ) {
        self.text = text
        self.rawText = rawText ?? text
        self.transportDiagnosticCodes = transportDiagnosticCodes
        self.validationPlan = validationPlan
        self.semanticPlan = semanticPlan
        self.engineIdentifier = engineIdentifier
        self.modelIdentifier = modelIdentifier
    }
}

struct SemanticEditingValidationChunk: Sendable, Equatable {
    let source: String
    let candidate: String
    let separatorAfter: String
    let scope: SemanticEditingScope
}

struct SemanticEditingValidationPlan: Sendable, Equatable {
    let leadingSeparator: String
    let chunks: [SemanticEditingValidationChunk]

    var reconstructedSource: String {
        assemble(chunks.map(\.source))
    }

    func assemble(_ values: [String]) -> String {
        guard values.count == chunks.count else { return reconstructedSourceFallback }
        var result = leadingSeparator
        for (value, chunk) in zip(values, chunks) {
            result += value
            result += chunk.separatorAfter
        }
        return result
    }

    private var reconstructedSourceFallback: String {
        var result = leadingSeparator
        for chunk in chunks {
            result += chunk.source
            result += chunk.separatorAfter
        }
        return result
    }
}

struct ProcessedTranscription: Sendable, Equatable {
    let engineText: String
    let deterministicText: String
    let finalText: String
    let semanticEditingOutcome: SemanticEditingOutcome
    let semanticCandidateText: String?
    let semanticEditingMode: SemanticEditingMode?
    let semanticPromptVersion: String?
    let validationReasonCodes: [String]
    let engineConfidence: Float?
    let requestSnapshot: TranscriptSnapshot?
    let semanticEditingDiagnostics: SemanticEditingDiagnostics
    let semanticEngineIdentifier: String?
    let semanticModelIdentifier: String?
    let pipelineVersion: String?
}

extension SemanticEditingOutcome {
    var diagnosticCode: String {
        switch self {
        case .disabled: return "disabled"
        case .notEligible(let reason): return "notEligible.\(reason?.description ?? "unknown")"
        case .edited: return "edited"
        case .sanitized(let summary):
            return summary.preservedOriginal ? "fullyRestored" : "partiallyRestored"
        case .unchangedClean: return "unchangedClean"
        case .unchanged: return "unchanged"
        case .degraded(let reason): return "degraded.\(reason.rawValue)"
        case .fallback(let reason): return "fallback.\(reason.logCode)"
        }
    }
}

enum TranscriptionOutcome: Sendable, Equatable {
    case transcript(ProcessedTranscription)
    case noSpeech

    var transcript: ProcessedTranscription? {
        guard case .transcript(let transcript) = self else { return nil }
        return transcript
    }
}

enum SemanticEditingError: Error, LocalizedError, Sendable {
    case unavailable(SemanticEditingUnavailableReason)
    case tooLong
    case timedOut
    case validationFailed(TranscriptEditValidationError)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return reason.description
        case .tooLong:
            return "The transcript is too long for safe on-device editing"
        case .timedOut:
            return "On-device editing timed out"
        case .validationFailed(let reason):
            return "Edited transcript validation failed: \(reason.description)"
        }
    }
}

extension SemanticEditingFallbackReason {
    init(error: Error) {
        if let validationError = error as? TranscriptEditValidationError {
            self = .validationFailed(validationError)
            return
        }

        guard let semanticError = error as? SemanticEditingError else {
            self = .generationFailed
            return
        }

        switch semanticError {
        case .unavailable(let reason):
            self = reason == .unsupportedProfileLocale
                ? .unsupportedProfileLocale
                : .unavailable
        case .tooLong:
            self = .oversized
        case .timedOut:
            self = .deadlineExceeded
        case .validationFailed(let reason):
            self = .validationFailed(reason)
        }
    }
}

protocol SemanticEditingService: Sendable {
    func availability(for locale: Locale) async -> SemanticEditingAvailability
    func edit(_ request: SemanticEditingRequest) async throws -> SemanticEditingResponse
}

/// Injectable operation-plan surface used by prompt-v5-ops. The legacy
/// `SemanticEditingService` spelling remains while v4 rollback is supported.
protocol SemanticPlanGenerating: SemanticEditingService {}

struct UnavailableSemanticEditingService: SemanticEditingService {
    let reason: SemanticEditingUnavailableReason

    func availability(for locale: Locale) async -> SemanticEditingAvailability {
        .unavailable(reason)
    }

    func edit(_ request: SemanticEditingRequest) async throws -> SemanticEditingResponse {
        throw SemanticEditingError.unavailable(reason)
    }
}

enum SemanticEditingServiceFactory {
    static func makeService() -> any SemanticEditingService {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return AppleSemanticEditingService()
        }
        #endif
        return UnavailableSemanticEditingService(reason: .requiresMacOS26)
    }

    static func currentAvailability(languageCode: String?) -> SemanticEditingAvailability {
        guard let languageCode else {
            return .unavailable(.unknownLanguage)
        }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return AppleSemanticEditingService.currentAvailability(
                for: Locale(identifier: languageCode)
            )
        }
        #endif
        return .unavailable(.requiresMacOS26)
    }
}
