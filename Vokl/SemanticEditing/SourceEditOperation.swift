import Foundation

struct SourceEditOperationID: RawRepresentable, Hashable, Sendable, Codable,
    CustomStringConvertible {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    var description: String { rawValue }
}

enum SourceEditOperationKind: String, Sendable, Equatable {
    case mandatoryHesitation
    case optionalDiscourse
    case abandonedStart
    case exactRepetition
    case explicitCorrection
    case boundedNormalization
    case glossaryCorrection
    case contextualASRCorrection
    case capitalization
}

enum SourceEditEvidence: Sendable, Equatable {
    case exactHesitation(canonical: String)
    case elongatedHesitation(canonical: String)
    case hesitationCluster(canonicals: [String])
    case sentenceInitialDiscourse(term: String)
    case parentheticalDiscourse(term: String)
    case grammaticallyStrandedDiscourse(term: String)
    case mechanicallyEligibleDiscourse(term: String)
    case adjacentExactRepetition(atoms: [String])
    case boundedExplicitCorrection(cue: String, replacementAtoms: [String])
    case boundedNormalization(source: String, replacement: String)
    case glossary(term: String)
    case contextualASR(confidence: Float?, rationale: String)
    case sentenceInitialCapitalization(atom: String)
}

enum SourceEditDisposition: String, Sendable, Equatable {
    case mandatory
    case optional
}

enum SourceEditActivation: String, Sendable, Equatable, Codable {
    case independent
    case withParent
    case withParentAfterSelectedSentencePrefix
}

/// Stable bundle identity for a lexical deletion and its host-derived repair
/// members. Deliberately excludes the derived gap/capitalization ranges and
/// replacements: changing host punctuation policy may replace child effects,
/// but must not change the authoritative lexical effect being reviewed.
enum SourceEditBundleIdentity {
    static func lexicalParent(
        snapshotSourceSHA256: String,
        snapshotGlossarySHA256: String,
        kind: SourceEditOperationKind,
        disposition: SourceEditDisposition,
        sourceRange: NSRange,
        expectedSource: String,
        replacement: String
    ) -> String {
        SourceStableIdentity.compactID(
            prefix: "bundle",
            canonicalID: SourceStableIdentity.digest(
            domain: SourceStableIdentity.bundleIdentityVersion,
            components: [
                "lexical-parent",
                snapshotSourceSHA256,
                snapshotGlossarySHA256,
                kind.rawValue,
                disposition.rawValue,
                String(sourceRange.location),
                String(sourceRange.length),
                SourceStableIdentity.rawSHA256(expectedSource),
                SourceStableIdentity.rawSHA256(replacement),
                SourceEditActivation.independent.rawValue,
                SourceStableIdentity.effectCanonicalizerVersion
            ]
            )
        )
    }
}

/// A source-anchored operation. `expectedSource` prevents a stale operation
/// from being applied to a different transcript or to an already-mutated one.
struct SourceEditOperation: Sendable, Equatable {
    let id: String
    let canonicalEffectID: String
    let operationID: SourceEditOperationID
    let snapshotID: String
    let snapshotSourceSHA256: String?
    let snapshotGlossarySHA256: String?
    let kind: SourceEditOperationKind
    let disposition: SourceEditDisposition
    let sourceRange: NSRange
    let expectedSource: String
    let replacement: String
    let evidence: SourceEditEvidence
    let atomIndices: [Int]
    let bundleID: String?
    let parentOperationID: SourceEditOperationID?
    let activation: SourceEditActivation
    let usesTransportAlias: Bool

    var isMandatory: Bool { disposition == .mandatory }

    /// `transportAliasID` preserves a supplied host ID only while a canonical
    /// source operation is rebased into a chunk. Persisted effect identity is
    /// always available as `canonicalEffectID`.
    init(
        transportAliasID: String? = nil,
        snapshotID: String,
        snapshotSourceSHA256: String? = nil,
        snapshotGlossarySHA256: String? = nil,
        kind: SourceEditOperationKind,
        disposition: SourceEditDisposition? = nil,
        sourceRange: NSRange,
        expectedSource: String,
        replacement: String,
        evidence: SourceEditEvidence,
        atomIndices: [Int],
        bundleID: String? = nil,
        parentOperationID: SourceEditOperationID? = nil,
        activation: SourceEditActivation = .independent
    ) {
        let resolvedDisposition = disposition
            ?? (kind == .mandatoryHesitation
                || kind == .exactRepetition
                || kind == .explicitCorrection
                || kind == .capitalization
                ? .mandatory
                : .optional)
        self.snapshotID = snapshotID
        self.snapshotSourceSHA256 = snapshotSourceSHA256
        self.snapshotGlossarySHA256 = snapshotGlossarySHA256
        self.kind = kind
        self.disposition = resolvedDisposition
        self.sourceRange = sourceRange
        self.expectedSource = expectedSource
        self.replacement = replacement
        self.evidence = evidence
        self.atomIndices = atomIndices
        let canonicalID = SourceStableIdentity.digest(
            domain: SourceStableIdentity.operationIdentityVersion,
            components: [
                snapshotSourceSHA256 ?? snapshotID,
                snapshotGlossarySHA256
                    ?? SourceStableIdentity.glossaryIdentitySHA256([]),
                kind.rawValue,
                resolvedDisposition.rawValue,
                String(sourceRange.location),
                String(sourceRange.length),
                SourceStableIdentity.rawSHA256(expectedSource),
                SourceStableIdentity.rawSHA256(replacement),
                "bundle"
            ]
                + (bundleID.map { ["present", $0] } ?? ["absent"])
                + ["parent"]
                + (parentOperationID.map { ["present", $0.rawValue] }
                    ?? ["absent"])
                + [
                    activation.rawValue,
                    SourceStableIdentity.effectCanonicalizerVersion
                ]
        )
        let stableID = SourceStableIdentity.compactID(
            prefix: "op",
            canonicalID: canonicalID
        )
        let alias = transportAliasID.flatMap { $0.isEmpty ? nil : $0 }
        let resolvedID = alias ?? stableID
        self.id = resolvedID
        self.canonicalEffectID = canonicalID
        self.operationID = SourceEditOperationID(rawValue: resolvedID)
        self.bundleID = bundleID
        self.parentOperationID = parentOperationID
        self.activation = activation
        self.usesTransportAlias = alias != nil && alias != stableID
    }
}

/// Codable, source-anchored evidence persisted with a recording. Unlike the
/// compact operation ID, this record is sufficient to audit and replay the
/// exact lexical change against the persisted request snapshot.
struct SemanticEditingOperationEvidenceRecord: Sendable, Equatable, Codable {
    let canonical: String?
    let canonicals: [String]?
    let term: String?
    let atoms: [String]?
    let cue: String?
    let replacementAtoms: [String]?
    let source: String?
    let replacement: String?
    let confidence: Float?
    let rationale: String?
}

struct SemanticEditingOperationRecord: Sendable, Equatable, Codable {
    let operationID: String
    let canonicalEffectID: String?
    let usesTransportAlias: Bool?
    let snapshotID: String
    let operationKind: String
    let disposition: String
    let utf16Location: Int
    let utf16Length: Int
    let expectedSource: String
    let replacement: String
    let atomIndices: [Int]
    let evidenceCategory: String
    let evidence: SemanticEditingOperationEvidenceRecord?
    let verifierAccepted: Bool?
    let rejectionCode: String?
    let bundleID: String?
    let parentOperationID: String?
    let activation: String?

    init(
        operation: SourceEditOperation,
        rejectionCode: String? = nil
    ) {
        self.operationID = operation.id
        self.canonicalEffectID = operation.canonicalEffectID
        self.usesTransportAlias = operation.usesTransportAlias
        self.snapshotID = operation.snapshotID
        self.operationKind = operation.kind.rawValue
        self.disposition = operation.disposition.rawValue
        self.utf16Location = operation.sourceRange.location
        self.utf16Length = operation.sourceRange.length
        self.expectedSource = operation.expectedSource
        self.replacement = operation.replacement
        self.atomIndices = operation.atomIndices
        self.evidenceCategory = Self.evidenceCategory(operation.evidence)
        self.evidence = Self.evidenceRecord(operation.evidence)
        if case .contextualASR = operation.evidence {
            self.verifierAccepted = true
        } else if case .glossary = operation.evidence,
                  operation.disposition == .optional {
            self.verifierAccepted = true
        } else {
            self.verifierAccepted = nil
        }
        self.rejectionCode = rejectionCode
        self.bundleID = operation.bundleID
        self.parentOperationID = operation.parentOperationID?.rawValue
        self.activation = operation.activation.rawValue
    }

    private static func evidenceCategory(_ evidence: SourceEditEvidence) -> String {
        switch evidence {
        case .exactHesitation, .elongatedHesitation, .hesitationCluster,
             .adjacentExactRepetition, .boundedNormalization,
             .sentenceInitialCapitalization:
            return "deterministicRule"
        case .sentenceInitialDiscourse, .parentheticalDiscourse,
             .grammaticallyStrandedDiscourse,
             .mechanicallyEligibleDiscourse:
            return "modelSelectedCandidate"
        case .boundedExplicitCorrection:
            return "explicitCue"
        case .glossary:
            return "glossary"
        case .contextualASR:
            return "contextualModelAgreement"
        }
    }

    private static func evidenceRecord(
        _ evidence: SourceEditEvidence
    ) -> SemanticEditingOperationEvidenceRecord {
        var canonical: String?
        var canonicals: [String]?
        var term: String?
        var atoms: [String]?
        var cue: String?
        var replacementAtoms: [String]?
        var source: String?
        var replacement: String?
        var confidence: Float?
        var rationale: String?
        switch evidence {
        case .exactHesitation(let value), .elongatedHesitation(let value):
            canonical = value
        case .hesitationCluster(let values):
            canonicals = values
        case .sentenceInitialDiscourse(let value),
             .parentheticalDiscourse(let value),
             .grammaticallyStrandedDiscourse(let value),
             .mechanicallyEligibleDiscourse(let value),
             .glossary(let value),
             .sentenceInitialCapitalization(let value):
            term = value
        case .adjacentExactRepetition(let values):
            atoms = values
        case .boundedExplicitCorrection(let value, let values):
            cue = value
            replacementAtoms = values
        case .boundedNormalization(let before, let after):
            source = before
            replacement = after
        case .contextualASR(let value, let explanation):
            confidence = value?.isFinite == true ? value : nil
            rationale = explanation
        }
        return SemanticEditingOperationEvidenceRecord(
            canonical: canonical,
            canonicals: canonicals,
            term: term,
            atoms: atoms,
            cue: cue,
            replacementAtoms: replacementAtoms,
            source: source,
            replacement: replacement,
            confidence: confidence,
            rationale: rationale
        )
    }
}

enum SourceEditLedgerError: Error, Sendable, Equatable {
    case outOfBounds(operationID: String)
    case staleSnapshot(operationID: String)
    case duplicateID(operationID: String)
    case protectedIntersection(operationID: String)
    case sourceMismatch(operationID: String)
    case overlappingOperation(operationID: String, acceptedOperationID: String)
    case inactiveDependent(operationID: String, parentOperationID: String?)
}

struct RejectedSourceEditOperation: Sendable, Equatable {
    let operation: SourceEditOperation
    let reason: SourceEditLedgerError
}

struct SourceEditLedgerValidation: Sendable, Equatable {
    let accepted: [SourceEditOperation]
    let rejected: [RejectedSourceEditOperation]
}

struct SourceEditApplication: Sendable, Equatable {
    let text: String
    let applied: [SourceEditOperation]
    let rejected: [RejectedSourceEditOperation]
}

/// Applies immutable-source ranges from the end of the transcript toward the
/// beginning. Operations are never rebased and overlapping edits are refused.
struct SourceEditLedger: Sendable {
    let snapshot: TranscriptSnapshot

    func validate(_ operations: [SourceEditOperation]) -> SourceEditLedgerValidation {
        let nsSource = snapshot.text as NSString
        let prioritized = operations.enumerated().sorted { lhs, rhs in
            if lhs.element.disposition != rhs.element.disposition {
                return lhs.element.disposition == .mandatory
            }
            if lhs.element.activation != rhs.element.activation {
                return lhs.element.activation == .independent
            }
            if lhs.element.sourceRange.location != rhs.element.sourceRange.location {
                return lhs.element.sourceRange.location < rhs.element.sourceRange.location
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var accepted: [SourceEditOperation] = []
        var rejected: [RejectedSourceEditOperation] = []
        var seenIDs = Set<String>()
        for operation in prioritized {
            let range = operation.sourceRange
            let error: SourceEditLedgerError?
            if !seenIDs.insert(operation.id).inserted {
                error = .duplicateID(operationID: operation.id)
            } else if operation.snapshotID != snapshot.id {
                error = .staleSnapshot(operationID: operation.id)
            } else if range.location < 0 || range.length < 0
                        || NSMaxRange(range) > nsSource.length {
                error = .outOfBounds(operationID: operation.id)
            } else if hasUnauthorizedProtectedIntersection(operation) {
                error = .protectedIntersection(operationID: operation.id)
            } else if nsSource.substring(with: range) != operation.expectedSource {
                error = .sourceMismatch(operationID: operation.id)
            } else if operation.activation != .independent,
                      !accepted.contains(where: {
                          $0.operationID == operation.parentOperationID
                      }) {
                error = .inactiveDependent(
                    operationID: operation.id,
                    parentOperationID: operation.parentOperationID?.rawValue
                )
            } else if let overlap = accepted.first(where: {
                NSIntersectionRange($0.sourceRange, range).length > 0
            }) {
                error = .overlappingOperation(
                    operationID: operation.id,
                    acceptedOperationID: overlap.id
                )
            } else {
                error = nil
            }

            if let error {
                rejected.append(RejectedSourceEditOperation(
                    operation: operation,
                    reason: error
                ))
            } else {
                accepted.append(operation)
            }
        }
        return SourceEditLedgerValidation(accepted: accepted, rejected: rejected)
    }

    private func hasUnauthorizedProtectedIntersection(
        _ operation: SourceEditOperation
    ) -> Bool {
        let intersecting = snapshot.protectedSpans.filter {
            NSIntersectionRange($0.range, operation.sourceRange).length > 0
        }
        guard !intersecting.isEmpty else { return false }
        guard operation.kind == .explicitCorrection,
              case .boundedExplicitCorrection = operation.evidence else { return true }
        // An explicit spoken correction may supersede a protected literal, but
        // only when the complete literal lies inside the source deletion.
        return intersecting.contains {
            $0.range.location < operation.sourceRange.location
                || NSMaxRange($0.range) > NSMaxRange(operation.sourceRange)
        }
    }

    func applyValidated(_ operations: [SourceEditOperation]) -> SourceEditApplication {
        let validation = validate(operations)
        let result = NSMutableString(string: snapshot.text)
        for operation in validation.accepted.sorted(by: {
            $0.sourceRange.location > $1.sourceRange.location
        }) {
            result.replaceCharacters(in: operation.sourceRange, with: operation.replacement)
        }
        return SourceEditApplication(
            text: result as String,
            applied: validation.accepted,
            rejected: validation.rejected
        )
    }

    /// Strict convenience for callers that require every operation to apply.
    func applying(_ operations: [SourceEditOperation]) throws -> String {
        let application = applyValidated(operations)
        if let reason = application.rejected.first?.reason { throw reason }
        return application.text
    }

}
