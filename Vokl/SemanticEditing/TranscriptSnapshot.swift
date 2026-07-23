import Foundation
import CryptoKit

/// An immutable UTF-16 view of a transcript. Atoms contain word-like content;
/// gaps contain every byte between atoms. Interleaving `gaps` and `atoms`
/// always reconstructs `text` exactly.
struct TranscriptSnapshot: Sendable, Equatable {
    struct Atom: Sendable, Equatable, Identifiable {
        let index: Int
        let surface: String
        let normalized: String
        let range: NSRange

        var id: Int { index }
    }

    struct Gap: Sendable, Equatable, Identifiable {
        let index: Int
        let text: String
        let range: NSRange

        var id: Int { index }
    }

    private static let atomPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}_]+(?:['’][\p{L}\p{N}_]+)*"#
    )

    /// Versioned, policy-bound SHA-256 identity. The prefix provides an
    /// explicit migration boundary for persisted diagnostics and operations.
    let id: String
    let identityPipelineVersion: String
    let text: String
    let sourceSHA256: String
    let atoms: [Atom]
    /// There is always one more gap than atom. Empty gaps are retained.
    let gaps: [Gap]
    let protectedSpans: [ProtectedTranscriptSpan]
    /// Ordered hashes of the effective glossary input used by snapshot
    /// identity. Raw terms already appear in protected spans when present in
    /// source; persisting hashes is sufficient to verify identity without
    /// duplicating terms that never occur in the transcript.
    let identityGlossaryTermSHA256s: [String]
    let effectGlossarySHA256: String

    init(
        _ text: String,
        glossaryTerms: [String] = [],
        additionalProtectedSpans: [ProtectedTranscriptSpan] = [],
        identityPipelineVersion: String = SemanticEditingPipelineVersion.v5
    ) {
        self.identityPipelineVersion = identityPipelineVersion
        self.text = text
        self.sourceSHA256 = SourceStableIdentity.rawSHA256(text)
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = Self.atomPattern.matches(in: text, range: fullRange)

        var builtAtoms: [Atom] = []
        var builtGaps: [Gap] = []
        builtAtoms.reserveCapacity(matches.count)
        builtGaps.reserveCapacity(matches.count + 1)

        var cursor = 0
        for (index, match) in matches.enumerated() {
            let gapRange = NSRange(
                location: cursor,
                length: match.range.location - cursor
            )
            builtGaps.append(Gap(
                index: index,
                text: nsText.substring(with: gapRange),
                range: gapRange
            ))

            let surface = nsText.substring(with: match.range)
            builtAtoms.append(Atom(
                index: index,
                surface: surface,
                normalized: surface
                    .precomposedStringWithCanonicalMapping
                    .lowercased()
                    .replacingOccurrences(of: "’", with: "'"),
                range: match.range
            ))
            cursor = NSMaxRange(match.range)
        }

        let finalGapRange = NSRange(
            location: cursor,
            length: nsText.length - cursor
        )
        builtGaps.append(Gap(
            index: matches.count,
            text: nsText.substring(with: finalGapRange),
            range: finalGapRange
        ))

        self.atoms = builtAtoms
        self.gaps = builtGaps
        let detected = ProtectedTranscriptSpanDetector.spans(in: text)
            + Self.sourceFirstProtectedSpans(
                in: text,
                glossaryTerms: glossaryTerms
            )
        let candidates = detected + additionalProtectedSpans.filter {
            $0.range.location >= 0
                && $0.range.length > 0
                && NSMaxRange($0.range) <= nsText.length
        }
        let resolvedProtectedSpans = candidates.enumerated().filter { offset, span in
            !candidates.prefix(offset).contains(where: {
                $0.kind == span.kind && $0.range == span.range && $0.literal == span.literal
            })
        }.map(\.element).sorted {
            if $0.range.location == $1.range.location {
                if $0.range.length == $1.range.length {
                    if $0.kind == $1.kind {
                        return $0.literal < $1.literal
                    }
                    return $0.kind.rawValue < $1.kind.rawValue
                }
                return $0.range.length > $1.range.length
            }
            return $0.range.location < $1.range.location
        }
        self.protectedSpans = resolvedProtectedSpans
        let normalizedGlossary = Self.effectiveGlossaryTerms(
            glossaryTerms
        )
        let glossaryHashes = normalizedGlossary.map {
            SourceStableIdentity.rawSHA256($0)
        }
        self.identityGlossaryTermSHA256s = glossaryHashes
        self.effectGlossarySHA256 = SourceStableIdentity.glossaryIdentitySHA256(
            glossaryHashes
        )
        self.id = SourceStableIdentity.transcriptSnapshotID(
            textSHA256: sourceSHA256,
            identityPipelineVersion: identityPipelineVersion,
            glossaryTermSHA256s: glossaryHashes,
            protectedSpans: resolvedProtectedSpans.map {
                (
                    kind: $0.kind.rawValue,
                    location: $0.range.location,
                    length: $0.range.length,
                    literalSHA256: SourceStableIdentity.rawSHA256($0.literal)
                )
            }
        )
    }

    /// Mirrors the runtime's effective glossary input exactly: only the first
    /// 64 entries participate, surrounding whitespace is ignored, and order,
    /// duplicates, casing, and Unicode representation remain significant.
    /// Over-binding equivalent policies is safe; under-binding distinct raw
    /// replacement policies would let stale operations cross snapshots.
    static func effectiveGlossaryTerms(
        _ terms: [String]
    ) -> [String] {
        return terms.prefix(64).compactMap { raw -> String? in
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= 128 else { return nil }
            return term
        }
    }

    private static func sourceFirstProtectedSpans(
        in text: String,
        glossaryTerms: [String]
    ) -> [ProtectedTranscriptSpan] {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var result: [ProtectedTranscriptSpan] = []
        let expressions: [(ProtectedTranscriptSpanKind, NSRegularExpression)] = [
            (.identifier, try! NSRegularExpression(pattern: #"\b[A-Z]{2,}[A-Z0-9]*\b"#)),
            (.number, try! NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_])(?:\d+(?:[.,]\d+)?[ \t]*(?:µm|μm|um|nm|mm|cm|kg|mg|ms|Hz|kHz|MHz|GHz)|[µμ]m)\b"#
            ))
        ]
        for (kind, expression) in expressions {
            result.append(contentsOf: expression.matches(in: text, range: fullRange).map {
                ProtectedTranscriptSpan(
                    range: $0.range,
                    literal: nsText.substring(with: $0.range),
                    kind: kind
                )
            })
        }
        result.append(contentsOf: glossarySpans(in: nsText, terms: glossaryTerms))
        result.append(contentsOf: literalRequestSpans(in: text, nsText: nsText))
        return result
    }

    private static func glossarySpans(
        in text: NSString,
        terms: [String]
    ) -> [ProtectedTranscriptSpan] {
        var result: [ProtectedTranscriptSpan] = []
        for rawTerm in terms.prefix(64) {
            let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= 128 else { continue }
            var location = 0
            while location < text.length {
                let range = text.range(
                    of: term,
                    options: [],
                    range: NSRange(location: location, length: text.length - location)
                )
                guard range.location != NSNotFound else { break }
                let beforeIsWord = range.location > 0
                    && isWordCodeUnit(text.character(at: range.location - 1))
                let afterIsWord = NSMaxRange(range) < text.length
                    && isWordCodeUnit(text.character(at: NSMaxRange(range)))
                if !beforeIsWord, !afterIsWord {
                    result.append(ProtectedTranscriptSpan(
                        range: range,
                        literal: text.substring(with: range),
                        kind: .identifier
                    ))
                }
                location = max(NSMaxRange(range), range.location + 1)
            }
        }
        return result
    }

    private static func literalRequestSpans(
        in text: String,
        nsText: NSString
    ) -> [ProtectedTranscriptSpan] {
        let scopeWords: Set<String> = [
            "all", "any", "both", "each", "either", "every", "few",
            "many", "neither", "never", "no", "none", "not", "other",
            "same", "several", "some", "very"
        ]
        let patterns = [
            #"(?i)\b(?:include|insert|keep|output|preserve|print|remove|repeat|replace|return|say|spell|type|write)\s+(?:(?:exact|exactly|just|literal|literally|only|the)\s+)*(?:(?:phrase|symbol|term|token|word)\s+)?[\"“‘']?([\p{L}\p{N}_]+)"#,
            #"(?i)\buse\s+[\"“‘']?([\p{L}\p{N}_]+)[\"”’']?\s+as\s+(?:the\s+)?(?:literal|placeholder|symbol|term|token|word)\b"#,
            #"(?i)\buse\s+(?:(?:the|exact|exactly|literal|literally)\s+)*(?:phrase|symbol|term|token|word)\s+[\"“‘']?([\p{L}\p{N}_]+)"#
        ]
        return patterns.flatMap { pattern -> [ProtectedTranscriptSpan] in
            let expression = try! NSRegularExpression(pattern: pattern)
            return expression.matches(
                in: text,
                range: NSRange(location: 0, length: nsText.length)
            ).compactMap { match in
                guard match.numberOfRanges > 1 else { return nil }
                let range = match.range(at: 1)
                guard range.location != NSNotFound else { return nil }
                let literal = nsText.substring(with: range)
                guard !scopeWords.contains(literal.lowercased()) else {
                    return nil
                }
                return ProtectedTranscriptSpan(
                    range: range,
                    literal: literal,
                    kind: .placeholder
                )
            }
        }
    }

    private static func isWordCodeUnit(_ value: unichar) -> Bool {
        guard let scalar = UnicodeScalar(value) else { return false }
        return CharacterSet.alphanumerics.contains(scalar) || scalar.value == 95
    }

    var reconstructedText: String {
        var result = ""
        for atom in atoms {
            result += gaps[atom.index].text
            result += atom.surface
        }
        result += gaps.last?.text ?? ""
        return result
    }

    func atomIndices(intersecting range: NSRange) -> [Int] {
        atoms.indices.filter {
            NSIntersectionRange(atoms[$0].range, range).length > 0
        }
    }

    func text(in range: NSRange) -> String? {
        let nsText = text as NSString
        guard range.location >= 0,
              range.length >= 0,
              NSMaxRange(range) <= nsText.length else { return nil }
        return nsText.substring(with: range)
    }

    func isProtected(_ range: NSRange) -> Bool {
        protectedSpans.contains {
            NSIntersectionRange($0.range, range).length > 0
        }
    }

    func protectedSpan(intersecting range: NSRange) -> ProtectedTranscriptSpan? {
        protectedSpans.first {
            NSIntersectionRange($0.range, range).length > 0
        }
    }

    func range(covering atomRange: Range<Int>) -> NSRange? {
        guard let first = atomRange.first,
              let last = atomRange.last,
              atoms.indices.contains(first),
              atoms.indices.contains(last) else { return nil }
        return NSRange(
            location: atoms[first].range.location,
            length: NSMaxRange(atoms[last].range) - atoms[first].range.location
        )
    }
}

/// Codable, replay-complete representation of the immutable source snapshot
/// stored with semantic-editing diagnostics. Ranges are persisted explicitly
/// as UTF-16 offsets so replay does not depend on Swift `String.Index`
/// behavior or on rerunning a newer tokenizer/protection policy.
struct SemanticEditingSnapshotRecord: Sendable, Equatable, Codable {
    struct Atom: Sendable, Equatable, Codable {
        let index: Int
        let surface: String
        let normalized: String
        let utf16Location: Int
        let utf16Length: Int
    }

    struct Gap: Sendable, Equatable, Codable {
        let index: Int
        let text: String
        let utf16Location: Int
        let utf16Length: Int
    }

    struct ProtectedSpan: Sendable, Equatable, Codable {
        let kind: String
        let literal: String
        let utf16Location: Int
        let utf16Length: Int
    }

    let schemaVersion: Int
    let snapshotID: String
    let identityVersion: String
    let identityPipelineVersion: String
    let canonicalizerVersion: String
    let protectionPolicyVersion: String
    let sourceSHA256: String
    let identityGlossaryTermSHA256s: [String]?
    let text: String
    let atoms: [Atom]
    let gaps: [Gap]
    let protectedSpans: [ProtectedSpan]

    init(snapshot: TranscriptSnapshot) {
        schemaVersion = 1
        snapshotID = snapshot.id
        identityVersion = SourceStableIdentity.snapshotIdentityVersion
        identityPipelineVersion = snapshot.identityPipelineVersion
        canonicalizerVersion = SourceStableIdentity.snapshotCanonicalizerVersion
        protectionPolicyVersion = SourceStableIdentity.protectionPolicyVersion
        sourceSHA256 = SourceStableIdentity.rawSHA256(snapshot.text)
        identityGlossaryTermSHA256s = snapshot.identityGlossaryTermSHA256s
        text = snapshot.text
        atoms = snapshot.atoms.map {
            Atom(
                index: $0.index,
                surface: $0.surface,
                normalized: $0.normalized,
                utf16Location: $0.range.location,
                utf16Length: $0.range.length
            )
        }
        gaps = snapshot.gaps.map {
            Gap(
                index: $0.index,
                text: $0.text,
                utf16Location: $0.range.location,
                utf16Length: $0.range.length
            )
        }
        protectedSpans = snapshot.protectedSpans.map {
            ProtectedSpan(
                kind: $0.kind.rawValue,
                literal: $0.literal,
                utf16Location: $0.range.location,
                utf16Length: $0.range.length
            )
        }
    }

    /// Reconstructs source bytes from the persisted atom/gap ledger rather
    /// than trusting the convenience `text` field.
    var reconstructedText: String? {
        guard gaps.count == atoms.count + 1,
              atoms.indices.allSatisfy({ atoms[$0].index == $0 }),
              gaps.indices.allSatisfy({ gaps[$0].index == $0 }) else {
            return nil
        }
        var result = ""
        for atom in atoms {
            result += gaps[atom.index].text
            result += atom.surface
        }
        result += gaps.last?.text ?? ""
        return result
    }

    var isReplayComplete: Bool {
        guard schemaVersion == 1,
              identityVersion == SourceStableIdentity.snapshotIdentityVersion,
              canonicalizerVersion == SourceStableIdentity.snapshotCanonicalizerVersion,
              protectionPolicyVersion == SourceStableIdentity.protectionPolicyVersion,
              let identityGlossaryTermSHA256s,
              reconstructedText == text,
              SourceStableIdentity.rawSHA256(text) == sourceSHA256 else {
            return false
        }
        let nsText = text as NSString
        var cursor = 0
        for index in atoms.indices {
            let gap = gaps[index]
            let atom = atoms[index]
            guard gap.utf16Location == cursor,
                  gap.utf16Length == (gap.text as NSString).length,
                  nsText.substring(with: NSRange(
                      location: gap.utf16Location,
                      length: gap.utf16Length
                  )) == gap.text else {
                return false
            }
            cursor += gap.utf16Length
            guard atom.utf16Location == cursor,
                  atom.utf16Length == (atom.surface as NSString).length,
                  atom.normalized == atom.surface
                    .precomposedStringWithCanonicalMapping
                    .lowercased()
                    .replacingOccurrences(of: "’", with: "'"),
                  nsText.substring(with: NSRange(
                      location: atom.utf16Location,
                      length: atom.utf16Length
                  )) == atom.surface else {
                return false
            }
            cursor += atom.utf16Length
        }
        guard let finalGap = gaps.last,
              finalGap.utf16Location == cursor,
              finalGap.utf16Length == (finalGap.text as NSString).length,
              finalGap.utf16Location + finalGap.utf16Length == nsText.length,
              nsText.substring(with: NSRange(
                  location: finalGap.utf16Location,
                  length: finalGap.utf16Length
              )) == finalGap.text else {
            return false
        }
        guard protectedSpans.allSatisfy({ span in
            let range = NSRange(
                location: span.utf16Location,
                length: span.utf16Length
            )
            guard let kind = ProtectedTranscriptSpanKind(rawValue: span.kind),
                  range.location >= 0, range.length > 0,
                  NSMaxRange(range) <= nsText.length else { return false }
            return ProtectedTranscriptSpanDetector.canonicalLiteral(
                nsText.substring(with: range),
                kind: kind
            ) == span.literal
        }) else {
            return false
        }

        let expectedSnapshotID = SourceStableIdentity.transcriptSnapshotID(
            identityVersion: identityVersion,
            canonicalizerVersion: canonicalizerVersion,
            protectionPolicyVersion: protectionPolicyVersion,
            textSHA256: sourceSHA256,
            identityPipelineVersion: identityPipelineVersion,
            glossaryTermSHA256s: identityGlossaryTermSHA256s,
            protectedSpans: protectedSpans.map {
                (
                    kind: $0.kind,
                    location: $0.utf16Location,
                    length: $0.utf16Length,
                    literalSHA256: SourceStableIdentity.rawSHA256($0.literal)
                )
            }
        )
        return expectedSnapshotID == snapshotID
    }
}

enum SourceStableIdentity {
    static let snapshotIdentityVersion = "transcript-snapshot-sha256-v1"
    static let snapshotCanonicalizerVersion = "utf16-source-atoms-v1"
    static let protectionPolicyVersion = "protected-source-spans-v1"
    static let operationIdentityVersion = "source-edit-effect-sha256-v5"
    static let bundleIdentityVersion = "source-edit-bundle-sha256-v5"
    static let effectCanonicalizerVersion = "source-first-effect-v1"
    static let glossaryIdentityVersion = "source-edit-glossary-sha256-v1"

    static func glossaryIdentitySHA256(_ termSHA256s: [String]) -> String {
        let identity = digest(
            domain: glossaryIdentityVersion,
            components: ["glossary-count", String(termSHA256s.count)]
                + termSHA256s.flatMap { ["glossary-term-sha256", $0] }
        )
        return identity.split(separator: ":").last.map(String.init)
            ?? rawSHA256(identity)
    }

    static func transcriptSnapshotID(
        identityVersion: String = snapshotIdentityVersion,
        canonicalizerVersion: String = snapshotCanonicalizerVersion,
        protectionPolicyVersion: String = SourceStableIdentity.protectionPolicyVersion,
        textSHA256: String,
        identityPipelineVersion: String,
        glossaryTermSHA256s: [String],
        protectedSpans: [(
            kind: String,
            location: Int,
            length: Int,
            literalSHA256: String
        )]
    ) -> String {
        digest(
            domain: identityVersion,
            components: [
                "text-sha256",
                textSHA256,
                "canonicalizer",
                canonicalizerVersion,
                "protection-policy",
                protectionPolicyVersion,
                "pipeline",
                identityPipelineVersion,
                "glossary-count",
                String(glossaryTermSHA256s.count)
            ]
                + glossaryTermSHA256s.flatMap {
                    ["glossary-term-sha256", $0]
                }
                + ["protected-span-count", String(protectedSpans.count)]
                + protectedSpans.map {
                    [
                        "protected-span",
                        $0.kind,
                        String($0.location),
                        String($0.length),
                        $0.literalSHA256
                    ].joined(separator: "\u{1e}")
                }
        )
    }

    /// Retained for small internal identities. New persisted identities should
    /// use a purpose-specific domain through `digest(domain:components:)`.
    static func digest(_ value: String) -> String {
        digest(domain: "source-stable-string-sha256-v1", components: [value])
    }

    static func digest(domain: String, components: [String]) -> String {
        var framed = Data()
        append(domain, to: &framed)
        for component in components {
            append(component, to: &framed)
        }
        return "\(domain):\(sha256Hex(framed))"
    }

    static func rawSHA256(_ value: String) -> String {
        sha256Hex(Data(value.utf8))
    }

    static func compactID(
        prefix: String,
        canonicalID: String,
        hexadecimalCount: Int = 24
    ) -> String {
        let digest = canonicalID.split(separator: ":").last.map(String.init)
            ?? rawSHA256(canonicalID)
        return "\(prefix)-\(digest.prefix(hexadecimalCount))"
    }

    private static func append(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        var length = UInt64(bytes.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(bytes)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
