import Foundation

struct SourceFirstPreparation: Sendable, Equatable {
    let snapshot: TranscriptSnapshot
    let candidates: SourceEditCandidateSet
    let mandatoryOperations: [SourceEditOperation]
    let optionalOperations: [SourceEditOperation]
    let derivedOperations: [SourceEditOperation]
    let baseline: SourceEditApplication
}

struct SemanticPlanApplicationResult: Sendable, Equatable {
    let text: String
    let appliedOperations: [SourceEditOperation]
    let diagnostics: SemanticEditingDiagnostics
}

func shouldActivateDerivedOperation(
    _ derived: SourceEditOperation,
    parentIDs: Set<SourceEditOperationID>,
    selectedPrimaries: [SourceEditOperation],
    availablePrimaries: [SourceEditOperation],
    snapshot: TranscriptSnapshot,
    excludedOperationIDs: Set<String>
) -> Bool {
    guard derived.activation != .independent,
          derived.parentOperationID.map(parentIDs.contains) == true,
          !excludedOperationIDs.contains(derived.id) else { return false }
    guard !selectedPrimaries.contains(where: { primary in
        primary.operationID != derived.parentOperationID
            && NSIntersectionRange(
                primary.sourceRange,
                derived.sourceRange
            ).length > 0
    }) else { return false }
    guard derived.activation == .withParentAfterSelectedSentencePrefix else {
        return true
    }

    guard let parent = selectedPrimaries.first(where: {
              $0.operationID == derived.parentOperationID
          }),
          let parentAtom = parent.atomIndices.first else { return false }
    var sentenceStart = parentAtom
    while sentenceStart > 0 {
        let gap = snapshot.gaps[sentenceStart].text
        if gap.unicodeScalars.contains(where: {
            $0.value == 10 || $0.value == 13
                || ".!?".unicodeScalars.contains($0)
        }) {
            break
        }
        sentenceStart -= 1
    }
    let selectedIDs = Set(selectedPrimaries.map(\.operationID))
    let availableByAtom = Dictionary(grouping: availablePrimaries) {
        $0.atomIndices.count == 1 ? $0.atomIndices[0] : -1
    }
    return (sentenceStart...parentAtom).allSatisfy { atomIndex in
        guard let candidates = availableByAtom[atomIndex],
              candidates.count == 1 else { return false }
        return selectedIDs.contains(candidates[0].operationID)
    }
}

/// Converts model output into source-anchored edits. No model-produced lexical
/// text is authoritative: optional IDs, bounded verified ASR repairs, and
/// individually safe formatting gaps are the only accepted inputs.
struct SourceFirstSemanticPlanValidator: Sendable {
    /// Contextual ASR is intentionally more conservative than ordinary
    /// copyediting. These closed categories mirror the semantic-unit classes
    /// declared by the v5 fixture contract. A verifier may confirm that a
    /// replacement sounds plausible, but it may not rewrite request intent,
    /// scope, uncertainty, ordering, or another meaning-bearing anchor.
    private static let semanticAnchors: Set<String> = [
        // Negation and exclusion.
        "cannot", "can't", "dont", "don't", "except", "neither", "never",
        "no", "none", "nor", "not", "unless", "without", "wont", "won't",
        // Requirement, permission, and modality.
        "can", "certain", "certainly", "could", "definitely", "mandatory",
        "may", "might", "must", "need", "needed", "needs", "optional",
        "require", "required", "requires", "requiring", "shall", "should",
        "strictly", "will", "would",
        // Request and preference intent.
        "ask", "asked", "asking", "please", "prefer", "preferred",
        "request", "requested", "want", "wanted", "wants", "wish",
        // Uncertainty and approximation. `sort` and `kind` protect the
        // uncertainty-bearing phrases "sort of" and "kind of" at their atoms.
        "about", "almost", "apparently", "approximately", "around", "guess",
        "kind", "likely", "maybe", "nearly", "perhaps", "possibly",
        "probably", "roughly", "sort", "sure", "think", "uncertain",
        "unlikely", "unsure",
        // Quantity, scope, conditions, and ordering.
        "after", "all", "always", "any", "before", "each", "every",
        "exactly", "finally", "first", "if", "last", "next", "only",
        "some", "then", "until",
        // Examples are part of the user's stated evidence and constraints.
        "example", "examples"
    ]

    private let analyzer = SourceFirstEditAnalyzer()

    func prepare(
        text: String,
        mode: SemanticEditingMode,
        locale: Locale,
        removeFillerWords: Bool,
        glossaryTerms: [String]
    ) -> SourceFirstPreparation {
        let snapshot = TranscriptSnapshot(text, glossaryTerms: glossaryTerms)
        let candidates = analyzer.analyze(
            snapshot,
            mode: mode,
            locale: locale,
            removeFillerWords: removeFillerWords
        )
        let required = candidates.mandatoryHesitations
            + candidates.mandatoryAbandonedStarts
            + candidates.exactRepetitions
            + candidates.explicitCorrections
        let requiredParentIDs = Set(required.map(\.operationID))
        let requiredDerived = candidates.derivedOperations.filter { derived in
            guard derived.parentOperationID.map(requiredParentIDs.contains) == true else {
                return false
            }
            return !required.contains { primary in
                primary.operationID != derived.parentOperationID
                    && NSIntersectionRange(
                        primary.sourceRange,
                        derived.sourceRange
                    ).length > 0
            }
        }
        let mandatory = (required + requiredDerived).map(makeMandatory)
        let optional = candidates.optionalDiscourse.map(makeOptional)
        let baseline = SourceEditLedger(snapshot: snapshot).applyValidated(mandatory)
        return SourceFirstPreparation(
            snapshot: snapshot,
            candidates: candidates,
            mandatoryOperations: mandatory,
            optionalOperations: optional,
            derivedOperations: candidates.derivedOperations,
            baseline: baseline
        )
    }

    func apply(
        _ plan: GeneratedSemanticPlan,
        to preparation: SourceFirstPreparation,
        mode: SemanticEditingMode,
        locale: Locale,
        removeFillerWords: Bool,
        glossaryTerms: [String],
        tokenEvidence: [EngineTranscriptTokenEvidence],
        requiresASROwnership: Bool = false
    ) -> SemanticPlanApplicationResult {
        var diagnostics = SemanticEditingDiagnostics(
            tokenEvidenceCount: tokenEvidence.count
        )
        diagnostics.chunkOutcomes = plan.chunkOutcomes
        diagnostics.retryCount = plan.chunkOutcomes.reduce(0) {
            $0 + max(0, $1.attemptCount - 1)
        }
        diagnostics.retryCount += plan.contextualASRProposals.filter {
            guard let code = $0.decisionCode else { return false }
            return code == "asr.verifierAcceptedAfterRetry"
                || code == "asr.verifierRejectedAfterRetry"
                || code.hasPrefix("asr.verifierRetryUnavailable.")
                || code.hasPrefix("asr.verifierRetrySkippedDeadline.")
                || code == "asr.verifierRetryMalformedSelection"
        }.count

        let groupedByID = Dictionary(
            grouping: preparation.optionalOperations,
            by: \.id
        )
        let ambiguousIDs = Set(groupedByID.compactMap { id, operations in
            operations.count > 1 ? id : nil
        })
        for id in ambiguousIDs.sorted() {
            reject("ops.ambiguousID", operationID: id, into: &diagnostics)
        }
        let suppliedByID = groupedByID.compactMapValues {
            $0.count == 1 ? $0[0] : nil
        }
        let suppliedIDs = preparation.optionalOperations.map(\.id).filter {
            suppliedByID[$0] != nil
        }
        let verification = SemanticOptionalDeletionVerifier.resolve(
            suppliedIDs: suppliedIDs,
            selectorIDs: plan.selectorOptionalOperationIDs,
            verifierIDs: plan.verifierOptionalOperationIDs,
            staleSuppliedIDs: SemanticOptionalDeletionVerifier.staleCandidateIDs(
                operationsByID: suppliedByID,
                snapshot: preparation.snapshot
            )
        )
        diagnostics.selectorSemanticOperationIDs = verification.selectorIDs
        diagnostics.verifierSemanticOperationIDs = verification.verifierIDs
        diagnostics.intersectedSemanticOperationIDs = verification.appliedIDs
        diagnostics.optionalDecisionTraces = plan.optionalDecisionTraces
        let verificationRejections = verification.rejections
            + plan.optionalVerificationRejections
        var seenVerificationRejections = Set<String>()
        for rejection in verificationRejections where seenVerificationRejections.insert(
            rejection.operationID + "\u{1f}" + rejection.reasonCode
        ).inserted {
            diagnostics.rejected.append(SemanticEditingDiagnosticDetail(
                code: rejection.reasonCode,
                operationID: rejection.operationID,
                chunkIndex: rejection.chunkIndex,
                detail: nil
            ))
        }
        for code in verification.diagnosticCodes where !diagnostics.rejected.contains(
            where: { $0.code == code && $0.operationID == nil }
        ) {
            diagnostics.rejected.append(SemanticEditingDiagnosticDetail(
                code: code,
                operationID: nil,
                chunkIndex: nil,
                detail: nil
            ))
        }
        if plan.selectedOptionalOperationIDs != verification.appliedIDs {
            diagnostics.rejected.append(SemanticEditingDiagnosticDetail(
                code: "ops.optionalFinalIntersectionMismatch",
                operationID: nil,
                chunkIndex: nil,
                detail: nil
            ))
        }
        var selected: [SourceEditOperation] = []
        var seen = Set<String>()
        for id in verification.appliedIDs {
            guard seen.insert(id).inserted else {
                reject("ops.duplicateID", operationID: id, into: &diagnostics)
                continue
            }
            guard !ambiguousIDs.contains(id) else { continue }
            guard let operation = suppliedByID[id] else {
                reject("ops.unknownID", operationID: id, into: &diagnostics)
                continue
            }
            guard isAllowedOptionalSelection(
                operation,
                snapshot: preparation.snapshot
            ) else {
                reject("ops.optionalPolicyRejected", operationID: id, into: &diagnostics)
                continue
            }
            selected.append(operation)
        }
        diagnostics.selectedSemanticOperationIDs = selected.map(\.id)

        let selectedOptionalParentIDs = Set(selected.map(\.operationID))
        let mandatoryIDs = Set(preparation.mandatoryOperations.map(\.id))
        let activatedDerived = preparation.derivedOperations.filter {
            shouldActivateDerivedOperation(
                $0,
                parentIDs: selectedOptionalParentIDs,
                selectedPrimaries: selected,
                availablePrimaries: preparation.optionalOperations,
                snapshot: preparation.snapshot,
                excludedOperationIDs: mandatoryIDs
            )
        }
        let activeSourceOperations = preparation.mandatoryOperations
            + selected + activatedDerived
        let asr = validatedASROperations(
            plan.contextualASRProposals,
            snapshot: preparation.snapshot,
            mode: mode,
            glossaryTerms: glossaryTerms,
            tokenEvidence: tokenEvidence,
            requiresOwnership: requiresASROwnership,
            reservedSourceRanges: activeSourceOperations.map(\.sourceRange),
            diagnostics: &diagnostics
        )
        diagnostics.selectedASROperationIDs = asr.map(\.id)
        var unclaimedASROperations = asr
        diagnostics.asrProposalRecords = plan.contextualASRProposals.map { proposal in
            let acceptedIndex = unclaimedASROperations.firstIndex {
                $0.atomIndices == proposal.sourceAtomIDs
                    && $0.replacement == proposal.replacementTokens.joined(separator: " ")
            }
            let operation = acceptedIndex.map {
                unclaimedASROperations.remove(at: $0)
            }
            let accepted = operation != nil
            let sourceRange: NSRange? = {
                guard let first = proposal.sourceAtomIDs.first,
                      let last = proposal.sourceAtomIDs.last,
                      proposal.sourceAtomIDs == proposal.sourceAtomIDs.sorted(),
                      zip(
                          proposal.sourceAtomIDs,
                          proposal.sourceAtomIDs.dropFirst()
                      ).allSatisfy({ $1 == $0 + 1 }) else {
                    return nil
                }
                return preparation.snapshot.range(covering: first..<(last + 1))
            }()
            let evidenceCategory: String?
            let evidenceValue: String?
            let evidenceRationale: String?
            let evidenceConfidence: Float?
            switch operation?.evidence {
            case .contextualASR(let confidence, let rationale):
                evidenceCategory = "contextualModelAgreement"
                evidenceValue = nil
                evidenceRationale = rationale
                evidenceConfidence = confidence
            case .glossary(let term):
                evidenceCategory = "glossary"
                evidenceValue = term
                evidenceRationale = proposal.rationale
                evidenceConfidence = nil
            case .some:
                evidenceCategory = "unknown"
                evidenceValue = nil
                evidenceRationale = proposal.rationale
                evidenceConfidence = nil
            case .none:
                evidenceCategory = "contextualModelProposal"
                evidenceValue = nil
                evidenceRationale = proposal.rationale
                evidenceConfidence = nil
            }
            return SemanticEditingASRProposalRecord(
                sourceAtomIDs: proposal.sourceAtomIDs,
                replacementTokens: proposal.replacementTokens,
                verifierAccepted: proposal.verifierAccepted,
                accepted: accepted,
                decisionCode: accepted
                    ? (proposal.decisionCode ?? "asr.accepted")
                    : (proposal.decisionCode ?? (proposal.verifierAccepted
                        ? "asr.deterministicGateRejected"
                        : "asr.verifierRejected")),
                operationID: operation?.id,
                canonicalEffectID: operation?.canonicalEffectID,
                snapshotID: preparation.snapshot.id,
                utf16Location: sourceRange?.location,
                utf16Length: sourceRange?.length,
                expectedSource: sourceRange.flatMap {
                    preparation.snapshot.text(in: $0)
                },
                replacement: proposal.replacementTokens.joined(separator: " "),
                operationKind: operation?.kind.rawValue,
                evidenceCategory: evidenceCategory,
                evidenceValue: evidenceValue,
                evidenceRationale: evidenceRationale,
                evidenceConfidence: evidenceConfidence,
                ownershipSnapshotID: proposal.ownership?.snapshotID,
                ownershipChunkIndex: proposal.ownership?.chunkIndex,
                ownershipUTF16Location: proposal.ownership?.sourceRange.location,
                ownershipUTF16Length: proposal.ownership?.sourceRange.length
            )
        }
        let requested = preparation.mandatoryOperations
            + selected + activatedDerived + asr
        let application = SourceEditLedger(snapshot: preparation.snapshot)
            .applyValidated(requested)
        diagnostics.appliedOperationIDs = application.applied.map(\.id)
        let selectedSemanticIDs = Set(selected.map(\.id))
        diagnostics.appliedSemanticOperationIDs = application.applied.compactMap {
            selectedSemanticIDs.contains($0.id) ? $0.id : nil
        }
        diagnostics.appliedOperationRecords = application.applied.map {
            SemanticEditingOperationRecord(operation: $0)
        }
        for rejection in application.rejected {
            let code = diagnosticCode(for: rejection.reason)
            diagnostics.rejectedOperationRecords.append(
                SemanticEditingOperationRecord(
                    operation: rejection.operation,
                    rejectionCode: code
                )
            )
            reject(
                code,
                operationID: rejection.operation.id,
                into: &diagnostics
            )
        }

        var finalText = application.text
        if let proposed = plan.formattedText, !proposed.isEmpty {
            let formatted = SourceGapFormattingSanitizer().sanitize(
                proposed: proposed,
                expected: application.text,
                glossaryTerms: glossaryTerms
            )
            finalText = formatted.text
            diagnostics.formattingGapRecords = formatted.gapRecords
            diagnostics.rejected.append(contentsOf: formatted.rejections)
        }

        let completion = SourceEditCompletionChecker().check(
            finalText,
            mode: mode,
            locale: locale,
            removeFillerWords: removeFillerWords,
            glossaryTerms: glossaryTerms
        )
        let rejectedMandatoryIDs = application.rejected.compactMap { rejection in
            rejection.operation.isMandatory ? rejection.operation.id : nil
        }
        diagnostics.residualRequiredOperationIDs = Array(Set(
            completion.residualMandatoryOperations.map(\.id)
                + rejectedMandatoryIDs
        )).sorted()
        return SemanticPlanApplicationResult(
            text: finalText,
            appliedOperations: application.applied,
            diagnostics: diagnostics
        )
    }

    /// Runs the same deterministic gates used after verification without
    /// authorizing or applying the proposal. This keeps unsafe or oversized
    /// model text out of the independent verifier prompt.
    func isDeterministicallyEligibleASRProposal(
        _ proposal: ContextualASRProposal,
        snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        glossaryTerms: [String],
        tokenEvidence: [EngineTranscriptTokenEvidence],
        reservedSourceRanges: [NSRange] = []
    ) -> Bool {
        var diagnostics = SemanticEditingDiagnostics()
        let preflight = ContextualASRProposal(
            sourceAtomIDs: proposal.sourceAtomIDs,
            replacementTokens: proposal.replacementTokens,
            rationale: proposal.rationale,
            verifierAccepted: true,
            decisionCode: proposal.decisionCode,
            ownership: proposal.ownership
        )
        return !validatedASROperations(
            [preflight],
            snapshot: snapshot,
            mode: mode,
            glossaryTerms: glossaryTerms,
            tokenEvidence: tokenEvidence,
            requiresOwnership: true,
            reservedSourceRanges: reservedSourceRanges,
            diagnostics: &diagnostics
        ).isEmpty
    }

    /// Applies deterministic ASR gates in source order and reserves each
    /// eligible span before the verifier budget is consumed. Overlapping
    /// alternatives therefore cannot starve an independent repair.
    func deterministicallyEligibleASRProposals(
        _ proposals: [ContextualASRProposal],
        snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        glossaryTerms: [String],
        tokenEvidence: [EngineTranscriptTokenEvidence],
        reservedSourceRanges: [NSRange]
    ) -> [ContextualASRProposal] {
        var reserved = reservedSourceRanges
        var eligible: [ContextualASRProposal] = []
        for proposal in proposals {
            guard isDeterministicallyEligibleASRProposal(
                proposal,
                snapshot: snapshot,
                mode: mode,
                glossaryTerms: glossaryTerms,
                tokenEvidence: tokenEvidence,
                reservedSourceRanges: reserved
            ) else { continue }
            eligible.append(proposal)
            if let first = proposal.sourceAtomIDs.first,
               let last = proposal.sourceAtomIDs.last,
               let range = snapshot.range(covering: first..<(last + 1)) {
                reserved.append(range)
            }
        }
        return eligible
    }

    private func validatedASROperations(
        _ proposals: [ContextualASRProposal],
        snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        glossaryTerms: [String],
        tokenEvidence: [EngineTranscriptTokenEvidence],
        requiresOwnership: Bool,
        reservedSourceRanges: [NSRange] = [],
        diagnostics: inout SemanticEditingDiagnostics
    ) -> [SourceEditOperation] {
        guard mode != .creativeProse else {
            for _ in proposals { reject("asr.disabledForProfile", into: &diagnostics) }
            return []
        }
        let budget = min(12, max(2, Int(ceil(Double(snapshot.atoms.count) / 100.0))))
        let alignedEvidence = alignedTokenEvidence(
            tokenEvidence,
            to: snapshot.atoms
        )
        var accepted: [SourceEditOperation] = []
        var seen = Set<String>()
        for proposal in proposals {
            guard !requiresOwnership || proposal.ownership != nil else {
                reject("asr.invalidOwnership", into: &diagnostics)
                continue
            }
            let key = proposal.sourceAtomIDs.map(String.init).joined(separator: ",")
                + "\u{1f}" + proposal.replacementTokens.joined(separator: "\u{1e}")
            guard seen.insert(key).inserted else {
                reject("asr.duplicateProposal", into: &diagnostics)
                continue
            }
            guard accepted.count < budget else {
                reject("asr.budgetExceeded", into: &diagnostics)
                continue
            }
            guard proposal.verifierAccepted else {
                reject(
                    proposal.decisionCode ?? "asr.verifierRejected",
                    into: &diagnostics
                )
                continue
            }
            let ids = proposal.sourceAtomIDs
            guard (1...3).contains(ids.count),
                  (1...3).contains(proposal.replacementTokens.count),
                  ids == ids.sorted(),
                  zip(ids, ids.dropFirst()).allSatisfy({ $1 == $0 + 1 }),
                  ids.allSatisfy(snapshot.atoms.indices.contains),
                  let first = ids.first,
                  let last = ids.last,
                  let range = snapshot.range(covering: first..<(last + 1)),
                  let expected = snapshot.text(in: range) else {
                reject("asr.invalidShape", into: &diagnostics)
                continue
            }
            if let ownership = proposal.ownership,
               !ownership.owns(sourceAtomIDs: ids, in: snapshot) {
                reject("asr.invalidOwnership", into: &diagnostics)
                continue
            }
            let overlapsReserved = reservedSourceRanges.contains {
                NSIntersectionRange($0, range).length > 0
            }
            let overlapsAcceptedASR = accepted.contains {
                NSIntersectionRange($0.sourceRange, range).length > 0
            }
            guard !overlapsReserved, !overlapsAcceptedASR else {
                reject("asr.overlap", into: &diagnostics)
                continue
            }
            let replacement = proposal.replacementTokens.joined(separator: " ")
            let glossaryTerm = authorizedGlossaryRepair(
                source: expected,
                replacement: replacement,
                range: range,
                snapshot: snapshot,
                glossaryTerms: glossaryTerms
            )
            let intersectsProtectedSpan = snapshot.isProtected(range)
            guard !intersectsProtectedSpan,
                  !ids.contains(where: {
                      isForbiddenASRAtom(snapshot.atoms[$0])
                  }),
                  !containsExactGlossaryAtom(
                      ids,
                      snapshot: snapshot,
                      glossaryTerms: glossaryTerms
                  ) else {
                reject("asr.forbiddenSpan", into: &diagnostics)
                continue
            }
            guard isValidASRReplacementTokens(proposal.replacementTokens) else {
                reject("asr.invalidReplacementTokens", into: &diagnostics)
                continue
            }
            guard ids.count == proposal.replacementTokens.count
                    || glossaryTerm != nil
                    || isWordBoundaryOnlyASRChange(
                        source: expected,
                        replacement: replacement
                    ) else {
                reject("asr.invalidTokenCardinality", into: &diagnostics)
                continue
            }
            let hasSufficientSimilarity: Bool
            if glossaryTerm != nil {
                hasSufficientSimilarity = true
            } else if ids.count == proposal.replacementTokens.count {
                let pairs = zip(ids, proposal.replacementTokens)
                var changedPairCount = 0
                hasSufficientSimilarity = pairs.allSatisfy { id, replacementToken in
                    let sourceToken = snapshot.atoms[id].surface
                    if sourceToken == replacementToken {
                        return true
                    }
                    changedPairCount += 1
                    return isSimilarASRRepair(
                        source: sourceToken,
                        replacement: replacementToken
                    )
                } && changedPairCount > 0
            } else {
                hasSufficientSimilarity = isSimilarASRRepair(
                    source: expected,
                    replacement: replacement
                )
            }
            guard hasSufficientSimilarity else {
                reject("asr.insufficientSimilarity", into: &diagnostics)
                continue
            }
            let confidences = ids.flatMap { id in
                alignedEvidence?[id].map(\.confidence) ?? []
            }
            let confidence = confidences.isEmpty
                ? nil
                : confidences.reduce(0, +) / Float(confidences.count)
            accepted.append(SourceEditOperation(
                snapshotID: snapshot.id,
                snapshotSourceSHA256: snapshot.sourceSHA256,
                snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
                kind: glossaryTerm == nil
                    ? .contextualASRCorrection
                    : .glossaryCorrection,
                disposition: .optional,
                sourceRange: range,
                expectedSource: expected,
                replacement: replacement,
                evidence: glossaryTerm.map(SourceEditEvidence.glossary)
                    ?? .contextualASR(
                        confidence: confidence,
                        rationale: proposal.rationale
                    ),
                atomIndices: ids
            ))
        }
        return accepted
    }

    private func isAllowedOptionalSelection(
        _ operation: SourceEditOperation,
        snapshot: TranscriptSnapshot
    ) -> Bool {
        guard operation.kind == .optionalDiscourse else { return true }
        guard !snapshot.isProtected(operation.sourceRange) else { return false }
        if hasStructurallyIncompleteTail(snapshot.text, atoms: snapshot.atoms) {
            return false
        }
        return true
    }

    private func hasStructurallyIncompleteTail(
        _ text: String,
        atoms: [TranscriptSnapshot.Atom]
    ) -> Bool {
        guard let last = atoms.last?.normalized else { return false }
        let incompleteTailTerms: Set<String> = [
            "a", "an", "and", "also", "because", "but", "for", "if",
            "need", "or", "the", "then", "to", "want", "when", "with"
        ]
        guard incompleteTailTerms.contains(last) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let final = trimmed.last else { return false }
        return !".!?…\"”’)]}".contains(final)
    }

    private func authorizedGlossaryRepair(
        source: String,
        replacement: String,
        range: NSRange,
        snapshot: TranscriptSnapshot,
        glossaryTerms: [String]
    ) -> String? {
        guard !source.contains(where: \.isNumber),
              !replacement.contains(where: \.isNumber),
              !containsSemanticAnchor(in: source),
              !containsSemanticAnchor(in: replacement) else { return nil }
        let normalizedReplacement = normalizedASRText(replacement)
        let terms = glossaryTerms.prefix(64).compactMap { raw -> (String, String)? in
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = normalizedASRText(term)
            guard !term.isEmpty, term.count <= 128, normalized.count >= 4 else {
                return nil
            }
            return (term, normalized)
        }
        guard let (term, target) = terms.first(where: {
            $0.1 == normalizedReplacement
        }), replacement == term else { return nil }
        let normalizedSource = normalizedASRText(source)
        guard !normalizedSource.isEmpty, normalizedSource != target else { return nil }
        let distance = levenshtein(Array(normalizedSource), Array(target))
        let maximumDistance = max(1, Int(ceil(Double(target.count) * 0.2)))
        let similarity = 1.0
            - Double(distance) / Double(max(normalizedSource.count, target.count))
        guard distance <= maximumDistance, similarity >= 0.8 else { return nil }

        guard !snapshot.isProtected(range) else { return nil }
        return term
    }

    private func containsSemanticAnchor(in text: String) -> Bool {
        TranscriptSnapshot(text).atoms.contains {
            Self.semanticAnchors.contains($0.normalized)
        }
    }

    /// Engine token timings may be BPE/subword pieces, so their array indices
    /// are not transcript atom IDs. Confidence is attached only after the
    /// complete evidence stream can be losslessly aligned to every atom.
    private func alignedTokenEvidence(
        _ evidence: [EngineTranscriptTokenEvidence],
        to atoms: [TranscriptSnapshot.Atom]
    ) -> [[EngineTranscriptTokenEvidence]]? {
        guard !evidence.isEmpty, !atoms.isEmpty else { return nil }
        var evidenceIndex = 0
        var groups: [[EngineTranscriptTokenEvidence]] = []
        groups.reserveCapacity(atoms.count)

        for atom in atoms {
            let target = normalizedASRText(atom.surface)
            guard !target.isEmpty else { return nil }
            var combined = ""
            var group: [EngineTranscriptTokenEvidence] = []
            while evidenceIndex < evidence.count, combined != target {
                let item = evidence[evidenceIndex]
                evidenceIndex += 1
                let piece = normalizedASRText(item.token)
                if piece.isEmpty { continue }
                combined += piece
                group.append(item)
                guard target.hasPrefix(combined) else { return nil }
            }
            guard combined == target, !group.isEmpty else { return nil }
            groups.append(group)
        }

        while evidenceIndex < evidence.count {
            guard normalizedASRText(evidence[evidenceIndex].token).isEmpty else {
                return nil
            }
            evidenceIndex += 1
        }
        return groups
    }

    private func isForbiddenASRAtom(_ atom: TranscriptSnapshot.Atom) -> Bool {
        if Self.semanticAnchors.contains(atom.normalized) { return true }
        if atom.surface.contains(where: \.isNumber) { return true }
        let letters = atom.surface.filter(\.isLetter)
        if letters.count > 1, letters.allSatisfy(\.isUppercase) { return true }
        if letters.first?.isUppercase == true { return true }
        return false
    }

    private func containsExactGlossaryAtom(
        _ ids: [Int],
        snapshot: TranscriptSnapshot,
        glossaryTerms: [String]
    ) -> Bool {
        let normalized = Set(TranscriptSnapshot.effectiveGlossaryTerms(
            glossaryTerms
        ).map {
            $0.precomposedStringWithCanonicalMapping.lowercased()
        })
        return ids.contains { normalized.contains(snapshot.atoms[$0].normalized) }
    }

    private func isValidASRReplacementTokens(_ tokens: [String]) -> Bool {
        guard (1...3).contains(tokens.count) else { return false }
        for token in tokens {
            guard token.count <= 64,
                  token == token.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.unicodeScalars.contains(where: { $0.properties.isWhitespace }) else {
                return false
            }
            let tokenSnapshot = TranscriptSnapshot(token)
            guard tokenSnapshot.atoms.count == 1,
                  tokenSnapshot.atoms[0].surface == token,
                  tokenSnapshot.gaps.allSatisfy({ $0.text.isEmpty }) else {
                return false
            }
            if !tokenSnapshot.protectedSpans.isEmpty
                || isForbiddenASRAtom(tokenSnapshot.atoms[0]) {
                return false
            }
        }
        return true
    }

    private func isSimilarASRRepair(source: String, replacement: String) -> Bool {
        let lhs = normalizedASRText(source)
        let rhs = normalizedASRText(replacement)
        guard !lhs.isEmpty, !rhs.isEmpty, source != replacement else { return false }
        if lhs == rhs {
            return removingASRWhitespace(source) == removingASRWhitespace(replacement)
        }
        // A strict prefix/suffix containment edit can silently append or remove
        // morphology, modality, or another lexical fragment while retaining a
        // deceptively high whole-token similarity score. Preserve it unless a
        // stronger glossary/engine-evidence operation authorizes the change.
        guard !lhs.hasPrefix(rhs), !rhs.hasPrefix(lhs),
              !lhs.hasSuffix(rhs), !rhs.hasSuffix(lhs) else {
            return false
        }
        let shorter = min(lhs.count, rhs.count)
        let longer = max(lhs.count, rhs.count)
        guard Double(shorter) / Double(longer) >= 0.65 else { return false }
        let distance = levenshtein(Array(lhs), Array(rhs))
        return 1.0 - Double(distance) / Double(longer) >= 0.70
            || isShortPhoneticMatch(lhs, rhs)
    }

    private func isShortPhoneticMatch(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = shortPhoneticKey(lhs),
              let right = shortPhoneticKey(rhs) else { return false }
        return left == right
    }

    private func shortPhoneticKey(_ value: String) -> String? {
        guard (4...6).contains(value.count) else { return nil }
        var key = value
        if key.count > 4, key.hasSuffix("e") {
            key.removeLast()
        }
        for (source, replacement) in [
            ("tch", "x"), ("sh", "x"), ("ch", "x"),
            ("ph", "f"), ("ck", "k")
        ] {
            key = key.replacingOccurrences(of: source, with: replacement)
        }
        return key
    }

    private func isWordBoundaryOnlyASRChange(
        source: String,
        replacement: String
    ) -> Bool {
        normalizedASRText(source) == normalizedASRText(replacement)
            && removingASRWhitespace(source) == removingASRWhitespace(replacement)
    }

    private func normalizedASRText(_ text: String) -> String {
        String(text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .unicodeScalars.filter(CharacterSet.alphanumerics.contains)
            .map(Character.init))
    }

    private func removingASRWhitespace(_ text: String) -> String {
        String(text.unicodeScalars.filter { !$0.properties.isWhitespace })
    }

    private func levenshtein(_ lhs: [Character], _ rhs: [Character]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var previous = Array(0...rhs.count)
        for (leftIndex, left) in lhs.enumerated() {
            var current = [leftIndex + 1]
            current.reserveCapacity(rhs.count + 1)
            for (rightIndex, right) in rhs.enumerated() {
                current.append(min(
                    current[rightIndex] + 1,
                    previous[rightIndex + 1] + 1,
                    previous[rightIndex] + (left == right ? 0 : 1)
                ))
            }
            previous = current
        }
        return previous[rhs.count]
    }

    private func makeMandatory(_ operation: SourceEditOperation) -> SourceEditOperation {
        SourceEditOperation(
            snapshotID: operation.snapshotID,
            snapshotSourceSHA256: operation.snapshotSourceSHA256,
            snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
            kind: operation.kind,
            disposition: .mandatory,
            sourceRange: operation.sourceRange,
            expectedSource: operation.expectedSource,
            replacement: operation.replacement,
            evidence: operation.evidence,
            atomIndices: operation.atomIndices,
            bundleID: operation.bundleID,
            parentOperationID: operation.parentOperationID,
            activation: operation.activation
        )
    }

    private func makeOptional(_ operation: SourceEditOperation) -> SourceEditOperation {
        SourceEditOperation(
            snapshotID: operation.snapshotID,
            snapshotSourceSHA256: operation.snapshotSourceSHA256,
            snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
            kind: operation.kind,
            disposition: .optional,
            sourceRange: operation.sourceRange,
            expectedSource: operation.expectedSource,
            replacement: operation.replacement,
            evidence: operation.evidence,
            atomIndices: operation.atomIndices,
            bundleID: operation.bundleID,
            parentOperationID: operation.parentOperationID,
            activation: operation.activation
        )
    }

    private func reject(
        _ code: String,
        operationID: String? = nil,
        into diagnostics: inout SemanticEditingDiagnostics
    ) {
        diagnostics.rejected.append(SemanticEditingDiagnosticDetail(
            code: code,
            operationID: operationID,
            chunkIndex: nil,
            detail: nil
        ))
    }

    private func diagnosticCode(for error: SourceEditLedgerError) -> String {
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

struct SemanticEditingFormattingGapRecord: Sendable, Equatable, Codable {
    let baseTextSHA256: String
    let gapIndex: Int
    let utf16Location: Int
    let utf16Length: Int
    let expectedGap: String
    let proposedGap: String
    let accepted: Bool
    let decisionCode: String
}

struct SourceGapFormattingResult: Sendable, Equatable {
    let text: String
    let rejections: [SemanticEditingDiagnosticDetail]
    let gapRecords: [SemanticEditingFormattingGapRecord]
}

struct SourceGapFormattingSanitizer: Sendable {
    private static let mutablePunctuation = CharacterSet(
        charactersIn: ".,;:!?…—–-'’\"“”‘"
    )

    func sanitize(
        proposed: String,
        expected: String,
        glossaryTerms: [String]
    ) -> SourceGapFormattingResult {
        let expectedSnapshot = TranscriptSnapshot(expected, glossaryTerms: glossaryTerms)
        let proposedSnapshot = TranscriptSnapshot(proposed, glossaryTerms: glossaryTerms)
        let expectedAtoms = expectedSnapshot.atoms.map(\.surface)
        let proposedAtoms = proposedSnapshot.atoms.map(\.surface)
        let alignment = alignedAtomIndices(expected: expectedAtoms, proposed: proposedAtoms)
        var rejections: [SemanticEditingDiagnosticDetail] = []
        var gapRecords: [SemanticEditingFormattingGapRecord] = []
        let baseTextSHA256 = SourceStableIdentity.rawSHA256(expected)
        if expectedAtoms != proposedAtoms {
            rejections.append(SemanticEditingDiagnosticDetail(
                code: "format.lexicalAtomMismatch",
                operationID: nil,
                chunkIndex: nil,
                detail: nil
            ))
        }
        let expectedProtected = expectedSnapshot.protectedSpans.map { "\($0.kind.rawValue):\($0.literal)" }
        let proposedProtected = proposedSnapshot.protectedSpans.map { "\($0.kind.rawValue):\($0.literal)" }
        if expectedProtected != proposedProtected {
            rejections.append(SemanticEditingDiagnosticDetail(
                code: "format.protectedLiteralChanged",
                operationID: nil,
                chunkIndex: nil,
                detail: nil
            ))
        }

        var gaps: [String] = []
        for (index, expectedGap) in expectedSnapshot.gaps.enumerated() {
            guard let proposedGapIndex = proposedGapIndex(
                forExpectedGap: index,
                expectedAtomCount: expectedAtoms.count,
                proposedAtomCount: proposedAtoms.count,
                alignment: alignment
            ) else {
                gaps.append(expectedGap.text)
                continue
            }
            let proposedGap = proposedSnapshot.gaps[proposedGapIndex]
            let isOwnedByProtectedLiteral = intersectsProtectedSpan(
                expectedGap,
                in: expectedSnapshot
            ) || intersectsProtectedSpan(proposedGap, in: proposedSnapshot)
            let isIntrawordBoundary = isIntrawordPunctuationGap(
                expectedGap.text,
                gapIndex: index,
                atomCount: expectedAtoms.count
            ) || isIntrawordPunctuationGap(
                proposedGap.text,
                gapIndex: proposedGapIndex,
                atomCount: proposedAtoms.count
            )
            let requiresExactGap = isOwnedByProtectedLiteral || isIntrawordBoundary

            if (!requiresExactGap || proposedGap.text == expectedGap.text),
               isSafe(proposedGap.text, relativeTo: expectedGap.text) {
                gaps.append(proposedGap.text)
                if proposedGap.text != expectedGap.text {
                    gapRecords.append(SemanticEditingFormattingGapRecord(
                        baseTextSHA256: baseTextSHA256,
                        gapIndex: index,
                        utf16Location: expectedGap.range.location,
                        utf16Length: expectedGap.range.length,
                        expectedGap: expectedGap.text,
                        proposedGap: proposedGap.text,
                        accepted: true,
                        decisionCode: "format.acceptedGap"
                    ))
                }
            } else {
                gaps.append(expectedGap.text)
                rejections.append(SemanticEditingDiagnosticDetail(
                    code: "format.unsafeGap",
                    operationID: nil,
                    chunkIndex: nil,
                    detail: String(index)
                ))
                if proposedGap.text != expectedGap.text {
                    gapRecords.append(SemanticEditingFormattingGapRecord(
                        baseTextSHA256: baseTextSHA256,
                        gapIndex: index,
                        utf16Location: expectedGap.range.location,
                        utf16Length: expectedGap.range.length,
                        expectedGap: expectedGap.text,
                        proposedGap: proposedGap.text,
                        accepted: false,
                        decisionCode: "format.unsafeGap"
                    ))
                }
            }
        }

        var text = ""
        for atom in expectedSnapshot.atoms {
            text += gaps[atom.index]
            text += atom.surface
        }
        text += gaps.last ?? ""
        return SourceGapFormattingResult(
            text: text,
            rejections: rejections,
            gapRecords: gapRecords
        )
    }

    /// Returns a monotonic exact-atom alignment. Formatting gaps are accepted
    /// only when their adjacent atoms are consecutive in this alignment, so a
    /// lexical mismatch invalidates its own boundary rather than the entire
    /// formatting proposal.
    private func alignedAtomIndices(
        expected: [String],
        proposed: [String]
    ) -> [Int: Int] {
        guard !expected.isEmpty, !proposed.isEmpty else { return [:] }

        // Formatted generation is bounded in production. Keep the validator
        // bounded as well if it is ever handed an unexpectedly large proposal;
        // prefix/suffix anchors still allow conservative local recovery.
        let maximumCells = 2_000_000
        guard expected.count + 1 <= maximumCells / (proposed.count + 1) else {
            return alignedPrefixAndSuffix(expected: expected, proposed: proposed)
        }

        let columns = proposed.count + 1
        var lengths = Array(
            repeating: 0,
            count: (expected.count + 1) * columns
        )
        for expectedIndex in 1...expected.count {
            for proposedIndex in 1...proposed.count {
                let cell = expectedIndex * columns + proposedIndex
                if expected[expectedIndex - 1] == proposed[proposedIndex - 1] {
                    lengths[cell] = lengths[(expectedIndex - 1) * columns + proposedIndex - 1] + 1
                } else {
                    lengths[cell] = max(
                        lengths[(expectedIndex - 1) * columns + proposedIndex],
                        lengths[expectedIndex * columns + proposedIndex - 1]
                    )
                }
            }
        }

        var alignment: [Int: Int] = [:]
        var expectedIndex = expected.count
        var proposedIndex = proposed.count
        while expectedIndex > 0, proposedIndex > 0 {
            if expected[expectedIndex - 1] == proposed[proposedIndex - 1] {
                alignment[expectedIndex - 1] = proposedIndex - 1
                expectedIndex -= 1
                proposedIndex -= 1
            } else if lengths[(expectedIndex - 1) * columns + proposedIndex]
                        > lengths[expectedIndex * columns + proposedIndex - 1] {
                expectedIndex -= 1
            } else {
                proposedIndex -= 1
            }
        }
        return alignment
    }

    private func alignedPrefixAndSuffix(
        expected: [String],
        proposed: [String]
    ) -> [Int: Int] {
        var alignment: [Int: Int] = [:]
        let sharedCount = min(expected.count, proposed.count)
        var prefixCount = 0
        while prefixCount < sharedCount,
              expected[prefixCount] == proposed[prefixCount] {
            alignment[prefixCount] = prefixCount
            prefixCount += 1
        }

        var expectedIndex = expected.count
        var proposedIndex = proposed.count
        while expectedIndex > prefixCount,
              proposedIndex > prefixCount,
              expected[expectedIndex - 1] == proposed[proposedIndex - 1] {
            alignment[expectedIndex - 1] = proposedIndex - 1
            expectedIndex -= 1
            proposedIndex -= 1
        }
        return alignment
    }

    private func proposedGapIndex(
        forExpectedGap gapIndex: Int,
        expectedAtomCount: Int,
        proposedAtomCount: Int,
        alignment: [Int: Int]
    ) -> Int? {
        if expectedAtomCount == 0 {
            return proposedAtomCount == 0 ? 0 : nil
        }
        if gapIndex == 0 {
            return alignment[0] == 0 ? 0 : nil
        }
        if gapIndex == expectedAtomCount {
            guard alignment[expectedAtomCount - 1] == proposedAtomCount - 1 else {
                return nil
            }
            return proposedAtomCount
        }
        guard let left = alignment[gapIndex - 1],
              let right = alignment[gapIndex],
              right == left + 1 else {
            return nil
        }
        return right
    }

    private func intersectsProtectedSpan(
        _ gap: TranscriptSnapshot.Gap,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        snapshot.protectedSpans.contains {
            NSIntersectionRange($0.range, gap.range).length > 0
        }
    }

    /// Punctuation with no whitespace between two word atoms can be lexical
    /// (`foo-bar`, `v1.2`, `A/B`) rather than presentational. It is therefore
    /// immutable; ordinary sentence punctuation remains eligible when the gap
    /// also contains whitespace.
    private func isIntrawordPunctuationGap(
        _ text: String,
        gapIndex: Int,
        atomCount: Int
    ) -> Bool {
        guard gapIndex > 0,
              gapIndex < atomCount,
              !text.unicodeScalars.contains(where: { $0.properties.isWhitespace }) else {
            return false
        }
        return text.unicodeScalars.contains {
            CharacterSet.punctuationCharacters.contains($0)
        }
    }

    private func isSafe(_ proposed: String, relativeTo expected: String) -> Bool {
        guard immutableSkeleton(proposed) == immutableSkeleton(expected) else { return false }
        var punctuationCount = 0
        var run = 0
        var longestRun = 0
        for scalar in proposed.unicodeScalars {
            if Self.mutablePunctuation.contains(scalar) {
                punctuationCount += 1
                run += 1
                longestRun = max(longestRun, run)
            } else if !scalar.properties.isWhitespace {
                run = 0
            }
        }
        return punctuationCount <= 12 && longestRun <= 4
    }

    private func immutableSkeleton(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            !$0.properties.isWhitespace && !Self.mutablePunctuation.contains($0)
        }.map(Character.init))
    }

}
