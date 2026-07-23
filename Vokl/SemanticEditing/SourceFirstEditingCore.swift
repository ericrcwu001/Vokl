import Foundation

struct SourceEditCandidateSet: Sendable, Equatable {
    let mandatoryHesitations: [SourceEditOperation]
    let mandatoryAbandonedStarts: [SourceEditOperation]
    let optionalDiscourse: [SourceEditOperation]
    let exactRepetitions: [SourceEditOperation]
    let explicitCorrections: [SourceEditOperation]
    let derivedOperations: [SourceEditOperation]

    var all: [SourceEditOperation] {
        mandatoryHesitations + mandatoryAbandonedStarts + optionalDiscourse + exactRepetitions
            + explicitCorrections + derivedOperations
    }
}

/// Finds source-anchored edits without rewriting the transcript. Protected-
/// aware hesitations, exact accidental repetitions, and structurally proven
/// corrections are mandatory; balanced discourse cleanup remains optional.
struct SourceFirstEditAnalyzer: Sendable {
    private static let discourseConnectors: Set<String> = [
        "and", "but", "because", "if", "so", "then", "therefore", "while"
    ]
    private static let comparisonPredecessors: Set<String> = [
        "feel", "feeling", "feels", "felt", "look", "looked", "looking",
        "looks", "seem", "seemed", "seeming", "seems", "sound", "sounded",
        "sounding", "sounds", "taste", "tastes", "tasting"
    ]
    private static let preferencePredecessors: Set<String> = [
        "i", "you", "we", "they", "he", "she", "would", "could", "should"
    ]
    private static let subjectPronouns: Set<String> = [
        "he", "i", "it", "she", "they", "we", "you"
    ]
    private static let nominalDeterminers: Set<String> = [
        "a", "an", "any", "her", "his", "its", "my", "our", "some",
        "that", "the", "their", "these", "this", "those", "your"
    ]
    private static let objectPronouns: Set<String> = [
        "her", "him", "it", "me", "them", "us", "you"
    ]
    private static let copularGovernors: Set<String> = [
        "am", "are", "be", "been", "being", "is", "was", "were"
    ]
    private static let modalOrAuxiliaryHeads: Set<String> = [
        "am", "are", "can", "could", "did", "do", "does", "had", "has",
        "have", "is", "may", "might", "must", "shall", "should", "was",
        "were", "will", "would"
    ]
    private static let examplePredecessors: Set<String> = [
        "example", "examples", "language", "languages", "tool", "tools"
    ]
    private static let likelyVerbs: Set<String> = [
        "add", "build", "change", "check", "create", "do", "find", "get",
        "have", "implement", "keep", "make", "read", "run", "show", "use", "write"
    ]
    private static let hesitationBoundaryFollowers: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those",
        "i", "you", "we", "they", "he", "she", "it",
        "to", "for", "from", "in", "of", "on", "with"
    ]
    private static let sentencePrefixDiscourseTerms: Set<String> = [
        "basically", "oh", "okay", "so", "yeah"
    ]
    private static let correctionPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:oh\s*[,;:]\s*)?(scratch\s+that|correction|no|sorry|i\s+mean|rather|actually|wait)\b\s*[,;:—-]*\s*"#
    )

    func analyze(
        _ snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        locale: Locale,
        removeFillerWords: Bool
    ) -> SourceEditCandidateSet {
        let hesitationBundles = operationBundles(
            mandatoryHesitations(
                in: snapshot,
                mode: mode,
                locale: locale,
                enabled: removeFillerWords
            ),
            snapshot: snapshot
        )
        let abandonedStarts = abandonedStartCandidates(
            in: snapshot,
            mode: mode,
            locale: locale,
            enabled: removeFillerWords
        )
        let optionalBundles = operationBundles(
            optionalDiscourseCandidates(
                in: snapshot,
                mode: mode,
                locale: locale,
                enabled: removeFillerWords
            ) + abandonedStarts.filter { !$0.isMandatory },
            snapshot: snapshot
        )
        let mandatoryDiscardOperations = abandonedStarts.filter(\.isMandatory)
        // Explicitly discarded restarts are a stronger, bounded form of the
        // generic `scratch that` correction cue. Keep the restart effect as
        // the single authoritative operation so the mandatory ledger cannot
        // reject a second, overlapping interpretation of the same cue.
        let correctionOperations = explicitCorrectionCandidates(
            in: snapshot,
            mode: mode,
            locale: locale
        ).filter { candidate in
            candidate.kind != .explicitCorrection
                || !mandatoryDiscardOperations.contains { discard in
                    NSIntersectionRange(
                        candidate.sourceRange,
                        discard.sourceRange
                    ).length > 0
                }
        }
        let discardedRestartBundles = operationBundles(
            mandatoryDiscardOperations,
            snapshot: snapshot
        )
        let correctionBundles = operationBundles(
            correctionOperations.filter { $0.kind == .explicitCorrection },
            snapshot: snapshot
        )
        let repetitionBundles = operationBundles(
            exactRepetitionCandidates(in: snapshot, mode: mode),
            snapshot: snapshot
        )
        return SourceEditCandidateSet(
            mandatoryHesitations: hesitationBundles.primary,
            mandatoryAbandonedStarts: discardedRestartBundles.primary,
            optionalDiscourse: optionalBundles.primary,
            exactRepetitions: repetitionBundles.primary,
            explicitCorrections: correctionBundles.primary
                + correctionOperations.filter { $0.kind != .explicitCorrection },
            derivedOperations: hesitationBundles.derived
                + optionalBundles.derived
                + discardedRestartBundles.derived
                + correctionBundles.derived
                + repetitionBundles.derived
        )
    }

    /// Conservatively offers clause-opening false starts when the speaker
    /// either restarts with the same first-person subject after an explicit
    /// dash or explicitly discards a bounded first-person setup.
    /// Comma-only clauses are intentionally excluded because they are too often
    /// meaningful appositives or ordinary coordination.
    func abandonedStartCandidates(
        in snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        locale: Locale,
        enabled: Bool
    ) -> [SourceEditOperation] {
        guard mode != .creativeProse, isEnglish(locale) else { return [] }
        let sameSubjectExpression = try! NSRegularExpression(
            pattern: #"(?i)(?:^|(?<=[.!?])\s+)(I\s+(?:was\s+going\s+to|want(?:ed)?\s+to|need(?:ed)?\s+to|think)\b[^.!?\r\n]{0,80}?)(?:\s*(?:—|--)\s*)(?=I\b)"#
        )
        let explicitDiscardExpression = try! NSRegularExpression(
            pattern: #"(?i)(?:^|(?<=[.!?])\s+)(?:(?:u+m+|u+h+|u+hm+|e+rm+|e+r+|h+m+)\s*[,;:]?\s+)?((?:let\s+me|I)\b[^.!?\r\n]{0,80}?(?:—|–|--)\s*(?:leave|discard|scratch)\s+that[.!?][ \t]*)(?=[^.!?\r\n]{0,240}[\p{L}\p{N}_][^.!?\r\n]{0,240}[.!?])"#
        )
        let nsText = snapshot.text as NSString
        let sameSubject: [SourceEditOperation] = enabled
            ? sameSubjectExpression.matches(
                in: snapshot.text,
                range: NSRange(location: 0, length: nsText.length)
            ).compactMap { match -> SourceEditOperation? in
                guard match.numberOfRanges > 1 else { return nil }
                let abandonedRange = match.range(at: 1)
                let fullRange = match.range
                guard abandonedRange.location != NSNotFound,
                      fullRange.location != NSNotFound,
                      !snapshot.isProtected(fullRange),
                      let firstAtomIndex = snapshot.atomIndices(
                          intersecting: abandonedRange
                      ).first,
                      let lastAtomIndex = snapshot.atomIndices(
                          intersecting: abandonedRange
                      ).last else { return nil }
                let lexicalRange = NSRange(
                    location: snapshot.atoms[firstAtomIndex].range.location,
                    length: NSMaxRange(snapshot.atoms[lastAtomIndex].range)
                        - snapshot.atoms[firstAtomIndex].range.location
                )
                guard let expected = snapshot.text(in: lexicalRange) else { return nil }
                return SourceEditOperation(
                    snapshotID: snapshot.id,
                    snapshotSourceSHA256: snapshot.sourceSHA256,
                    snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
                    kind: .abandonedStart,
                    disposition: .optional,
                    sourceRange: lexicalRange,
                    expectedSource: expected,
                    replacement: "",
                    evidence: .boundedNormalization(source: expected, replacement: ""),
                    atomIndices: snapshot.atomIndices(intersecting: abandonedRange)
                )
            }
            : []
        let explicitDiscard = explicitDiscardExpression.matches(
            in: snapshot.text,
            range: NSRange(location: 0, length: nsText.length)
        ).compactMap { match -> SourceEditOperation? in
            guard match.numberOfRanges > 1 else { return nil }
            let abandonedRange = match.range(at: 1)
            guard abandonedRange.location != NSNotFound,
                  !snapshot.isProtected(abandonedRange),
                  let expected = snapshot.text(in: abandonedRange) else { return nil }
            var sourceRange = abandonedRange
            var expectedSource = expected
            var replacement = ""
            if let followingAtom = snapshot.atoms.first(where: {
                $0.range.location >= NSMaxRange(abandonedRange)
            }), canCapitalize(followingAtom),
               !snapshot.isProtected(followingAtom.range) {
                sourceRange.length = NSMaxRange(followingAtom.range)
                    - sourceRange.location
                guard let expandedSource = snapshot.text(in: sourceRange) else {
                    return nil
                }
                expectedSource = expandedSource
                replacement = capitalizedFirstLetter(followingAtom.surface)
            }
            return SourceEditOperation(
                snapshotID: snapshot.id,
                snapshotSourceSHA256: snapshot.sourceSHA256,
                snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
                kind: .explicitCorrection,
                disposition: .mandatory,
                sourceRange: sourceRange,
                expectedSource: expectedSource,
                replacement: replacement,
                evidence: .boundedExplicitCorrection(
                    cue: "explicit discarded restart",
                    replacementAtoms: []
                ),
                atomIndices: snapshot.atomIndices(intersecting: abandonedRange)
            )
        }
        return sameSubject + explicitDiscard
    }

    func mandatoryHesitations(
        in snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        locale: Locale,
        enabled: Bool
    ) -> [SourceEditOperation] {
        guard enabled, isEnglish(locale) else { return [] }

        let eligible = snapshot.atoms.map {
            hesitationEvidence($0.normalized) != nil
                && isMandatoryHesitation($0, in: snapshot)
        }
        var result: [SourceEditOperation] = []
        var index = 0
        while index < snapshot.atoms.count {
            guard eligible[index] else {
                index += 1
                continue
            }
            var upperBound = index + 1
            while upperBound < snapshot.atoms.count,
                  eligible[upperBound],
                  isOnlyPunctuationAndWhitespace(snapshot.gaps[upperBound].text) {
                upperBound += 1
            }
            if let operation = localHesitationOperation(
                atomRange: index..<upperBound,
                snapshot: snapshot
            ) {
                result.append(operation)
            }
            index = upperBound
        }
        _ = mode // Creative uses the same protected-aware standalone rule.
        return result
    }

    func optionalDiscourseCandidates(
        in snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        locale: Locale,
        enabled: Bool
    ) -> [SourceEditOperation] {
        guard enabled,
              mode != .creativeProse,
              isEnglish(locale) else { return [] }

        return snapshot.atoms.compactMap { atom in
            guard ["basically", "like", "oh", "okay", "so", "yeah"]
                    .contains(atom.normalized),
                  !snapshot.isProtected(atom.range),
                  !isLiteralReference(atom.index, in: snapshot) else { return nil }

            let previous = atom.index > 0 ? snapshot.atoms[atom.index - 1].normalized : nil
            let next = atom.index + 1 < snapshot.atoms.count
                ? snapshot.atoms[atom.index + 1].normalized
                : nil
            if atom.normalized == "so",
               isClearlyLexicalSo(
                   at: atom.index,
                   next: next,
                   in: snapshot
               ) {
                return nil
            }
            if atom.normalized == "yeah",
               isTerminalDiscourseAtom(atom.index, in: snapshot) {
                return nil
            }
            if atom.normalized == "oh",
               overlapsCorrectionCue(atom.range, in: snapshot) {
                return nil
            }
            if atom.normalized == "like" {
                guard !isLiteralLikeImperative(atom.index, in: snapshot),
                      !isClearlyLexicalLike(previous: previous, next: next),
                      !isTerminalLike(atom.index, in: snapshot),
                      !isCommaIntroducedNominalLikeComplement(
                          atom.index,
                          in: snapshot
                      ),
                      !isPronounInfinitiveLikeComplement(
                          atom.index,
                          in: snapshot
                      ),
                      !isDemonstrativeAuxiliaryLikeComplement(
                          atom.index,
                          in: snapshot
                      ),
                      !isNegationScopedNominalComparison(
                          atom.index,
                          in: snapshot
                      ),
                      !isWhitespaceBoundedGovernedLikeComplement(
                          atom.index,
                          in: snapshot
                      ),
                      !hasBoundedProtectedLikeComplement(
                          after: atom.index,
                          in: snapshot
                      ),
                      !isBoundedNumericLike(atom.index, in: snapshot),
                      !hasClauseBoundedCoordinatedExampleSeries(
                          containing: atom.index,
                          in: snapshot
                      ),
                      (!isSentenceStart(atom, in: snapshot)
                        || isExplicitSentenceInitialDiscourseLike(
                            atom.index,
                            in: snapshot
                        )),
                      !hasClauseScopedExampleAnchor(
                          around: atom.index,
                          in: snapshot
                      ) else { return nil }
            }
            let evidence: SourceEditEvidence?
            if isSentenceStart(atom, in: snapshot) {
                evidence = .sentenceInitialDiscourse(term: atom.surface)
            } else if isParenthetical(atom, in: snapshot) {
                evidence = .parentheticalDiscourse(term: atom.surface)
            } else if hasTrailingDiscourseDelimiter(atom.index, in: snapshot) {
                evidence = .parentheticalDiscourse(term: atom.surface)
            } else {
                // Eligibility is intentionally broader than semantic
                // selection. Every source-safe discourse-shaped atom reaches
                // the selector and its blind verifier; meaningful uses are
                // preserved unless both independent passes approve deletion.
                evidence = .mechanicallyEligibleDiscourse(term: atom.surface)
            }
            guard let evidence else { return nil }
            return deletionOperation(
                kind: .optionalDiscourse,
                atomRange: atom.index..<(atom.index + 1),
                evidence: evidence,
                snapshot: snapshot
            )
        }
    }

    func exactRepetitionCandidates(
        in snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode
    ) -> [SourceEditOperation] {
        guard mode != .creativeProse, snapshot.atoms.count >= 2 else { return [] }
        var result: [SourceEditOperation] = []
        var index = 0
        while index < snapshot.atoms.count {
            var runEnd = index + 1
            while runEnd < snapshot.atoms.count {
                let previous = snapshot.atoms[runEnd - 1]
                let atom = snapshot.atoms[runEnd]
                let gap = snapshot.gaps[runEnd].text
                guard previous.surface == atom.surface,
                      isUnpunctuatedRepetitionGap(gap),
                      !containsSentenceBoundary(gap) else { break }
                runEnd += 1
            }
            guard runEnd - index >= 2 else {
                index += 1
                continue
            }
            let run = index..<runEnd
            // A literal-repeat request may protect only the retained head.
            // Treat any protection in the run as a veto so mandatory cleanup
            // cannot silently remove part of the requested repetition.
            guard run.allSatisfy({ atomIndex in
                !snapshot.isProtected(snapshot.atoms[atomIndex].range)
                    && !isLiteralReference(atomIndex, in: snapshot)
            }) else {
                index = runEnd
                continue
            }
            if let operation = deletionOperation(
                kind: .exactRepetition,
                atomRange: (index + 1)..<runEnd,
                evidence: .adjacentExactRepetition(
                    atoms: [snapshot.atoms[index].surface]
                ),
                snapshot: snapshot
            ) {
                result.append(operation)
            }
            index = runEnd
        }
        return result
    }

    func explicitCorrectionCandidates(
        in snapshot: TranscriptSnapshot,
        mode: SemanticEditingMode,
        locale: Locale
    ) -> [SourceEditOperation] {
        guard isEnglish(locale), !snapshot.atoms.isEmpty else { return [] }
        let nsText = snapshot.text as NSString
        let matches = Self.correctionPattern.matches(
            in: snapshot.text,
            range: NSRange(location: 0, length: nsText.length)
        )
        var result: [SourceEditOperation] = []
        for match in matches {
            guard !snapshot.isProtected(match.range),
                  let precedingAtomIndex = snapshot.atoms.lastIndex(where: {
                      NSMaxRange($0.range) <= match.range.location
                  }),
                  let firstReplacement = snapshot.atoms.firstIndex(where: {
                      $0.range.location >= NSMaxRange(match.range)
                  }),
                  firstReplacement < snapshot.atoms.count else { continue }

            let cue = nsText.substring(with: match.range)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedCue = cue.lowercased()
            if normalizedCue.contains("rather") { continue }
            if match.numberOfRanges > 1,
               match.range(at: 1).location != NSNotFound,
               nsText.substring(with: match.range(at: 1)).lowercased() == "no",
               !cue.contains(where: { ",;:—-".contains($0) }) {
                continue
            }
            if normalizedCue.contains("actually"), precedingAtomIndex + 1 < snapshot.atoms.count,
               containsSentenceBoundary(snapshot.gaps[precedingAtomIndex + 1].text) {
                continue
            }
            let strongCue = cue.lowercased().contains("scratch that")
                || cue.lowercased().contains("correction")
            let gapBeforeCue = nsText.substring(with: NSRange(
                location: NSMaxRange(snapshot.atoms[precedingAtomIndex].range),
                length: match.range.location
                    - NSMaxRange(snapshot.atoms[precedingAtomIndex].range)
            ))
            if !strongCue, containsSentenceBoundary(gapBeforeCue) {
                continue
            }
            // `oh, sorry` embedded in a comma-delimited list is ambiguous:
            // it may be an aside rather than a bounded replacement. Require
            // a stronger dash/semicolon/colon boundary for mandatory host
            // cleanup. Bare `sorry` keeps its separate overlap rule.
            if !strongCue, normalizedCue.hasPrefix("oh"),
               !gapBeforeCue.contains(where: { ";:—–-".contains($0) }) {
                continue
            }
            let precedingEnd = precedingAtomIndex + 1
            let maximum = min(6, precedingEnd, snapshot.atoms.count - firstReplacement)
            guard maximum > 0,
                  let spanLength = correctionSpanLength(
                    before: precedingEnd,
                    replacementStart: firstReplacement,
                    maximum: maximum,
                    atoms: snapshot.atoms,
                    strongCue: strongCue,
                    mode: mode
                  ) else { continue }

            let supersededStart = precedingEnd - spanLength
            let operationStart = nestedSentenceInitialPrefaceStart(
                before: supersededStart,
                cue: normalizedCue,
                snapshot: snapshot
            ) ?? supersededStart
            let replacementAtoms = Array(
                snapshot.atoms[firstReplacement..<(firstReplacement + spanLength)]
            )
            let deletionRange = NSRange(
                location: snapshot.atoms[operationStart].range.location,
                length: NSMaxRange(match.range) - snapshot.atoms[operationStart].range.location
            )
            var range = deletionRange
            var replacement = ""
            let firstReplacementAtom = snapshot.atoms[firstReplacement]
            if isSentenceStart(snapshot.atoms[operationStart], in: snapshot),
               canCapitalize(firstReplacementAtom),
               !snapshot.isProtected(firstReplacementAtom.range) {
                range.length = NSMaxRange(firstReplacementAtom.range) - range.location
                replacement = capitalizedFirstLetter(firstReplacementAtom.surface)
            }
            guard let expected = snapshot.text(in: range) else { continue }
            result.append(SourceEditOperation(
                snapshotID: snapshot.id,
                snapshotSourceSHA256: snapshot.sourceSHA256,
                snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
                kind: .explicitCorrection,
                disposition: .mandatory,
                sourceRange: range,
                expectedSource: expected,
                replacement: replacement,
                evidence: .boundedExplicitCorrection(
                    cue: cue,
                    replacementAtoms: replacementAtoms.map(\.surface)
                ),
                atomIndices: snapshot.atomIndices(intersecting: deletionRange)
            ))
            if let normalization = correctionBoundaryNormalization(
                afterAtom: firstReplacement + spanLength - 1,
                snapshot: snapshot
            ) {
                result.append(normalization)
            }
        }
        return result
    }

    private func nestedSentenceInitialPrefaceStart(
        before atomIndex: Int,
        cue: String,
        snapshot: TranscriptSnapshot
    ) -> Int? {
        guard cue.contains("sorry"), atomIndex >= 2 else { return nil }
        let first = atomIndex - 2
        let second = atomIndex - 1
        guard snapshot.atoms[first].normalized == "i",
              snapshot.atoms[second].normalized == "mean",
              isSentenceStart(snapshot.atoms[first], in: snapshot),
              snapshot.gaps[second].text.allSatisfy(\.isWhitespace),
              snapshot.gaps[atomIndex].text.allSatisfy({
                  $0.isWhitespace || ",;:—-".contains($0)
              }),
              !snapshot.isProtected(NSRange(
                  location: snapshot.atoms[first].range.location,
                  length: snapshot.atoms[atomIndex].range.location
                      - snapshot.atoms[first].range.location
              )) else { return nil }
        return first
    }

    private func correctionBoundaryNormalization(
        afterAtom atomIndex: Int,
        snapshot: TranscriptSnapshot
    ) -> SourceEditOperation? {
        let nextIndex = atomIndex + 1
        guard snapshot.atoms.indices.contains(atomIndex),
              snapshot.atoms.indices.contains(nextIndex),
              ["and", "but", "or", "so", "then"].contains(
                snapshot.atoms[nextIndex].normalized
              ) else { return nil }
        let gap = snapshot.gaps[nextIndex]
        guard !containsLineBreak(gap.text),
              gap.text.contains("—") || gap.text.contains("-"),
              gap.text.allSatisfy({ $0.isWhitespace || "—-".contains($0) }),
              !snapshot.isProtected(gap.range) else { return nil }
        return SourceEditOperation(
            snapshotID: snapshot.id,
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: .boundedNormalization,
            disposition: .mandatory,
            sourceRange: gap.range,
            expectedSource: gap.text,
            replacement: ", ",
            evidence: .boundedNormalization(source: gap.text, replacement: ", "),
            atomIndices: []
        )
    }

    private func hesitationEvidence(_ token: String) -> SourceEditEvidence? {
        let canonical: String?
        switch token {
        case "um": canonical = "um"
        case "uh": canonical = "uh"
        case "uhm": canonical = "uhm"
        case "erm": canonical = "erm"
        case "er": canonical = "er"
        case "hmm": canonical = "hmm"
        default:
            if token.range(of: #"^u+m{2,}$"#, options: .regularExpression) != nil {
                canonical = "um"
            } else if token.range(of: #"^u+h{2,}$"#, options: .regularExpression) != nil {
                canonical = "uh"
            } else if token.range(of: #"^u+hm{2,}$"#, options: .regularExpression) != nil {
                canonical = "uhm"
            } else if token.range(of: #"^e+rm{2,}$"#, options: .regularExpression) != nil {
                canonical = "erm"
            } else if token.range(of: #"^e+r{2,}$"#, options: .regularExpression) != nil {
                canonical = "er"
            } else if token.range(of: #"^h+m{3,}$"#, options: .regularExpression) != nil {
                canonical = "hmm"
            } else {
                canonical = nil
            }
        }
        guard let canonical else { return nil }
        return token == canonical
            ? .exactHesitation(canonical: canonical)
            : .elongatedHesitation(canonical: canonical)
    }

    private func isMandatoryHesitation(
        _ atom: TranscriptSnapshot.Atom,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard !snapshot.isProtected(atom.range),
              !isLiteralReference(atom.index, in: snapshot),
              !isMeasurementUnit(atom.index, in: snapshot),
              !isAmbiguousHesitationAfterProtectedIdentifier(
                  atom.index,
                  in: snapshot
              ),
              !isBoundedUhParticle(atom.index, in: snapshot) else { return false }
        let letters = atom.surface.filter(\.isLetter)
        if letters.count >= 2, letters.allSatisfy(\.isUppercase) { return false }
        if atom.normalized == "er", letters.first?.isUppercase == true { return false }
        if atom.normalized == "uh",
           snapshot.atoms.indices.contains(atom.index + 1),
           snapshot.atoms[atom.index + 1].normalized == "huh",
           snapshot.gaps[atom.index + 1].text.allSatisfy({
               "-‐‑‒–—".contains($0)
           }) {
            return false
        }
        if atom.index > 0,
           letters.first?.isUppercase == true,
           letters.dropFirst().allSatisfy(\.isLowercase),
           !isSentenceStart(atom, in: snapshot) {
            return false
        }
        return true
    }

    private func localHesitationOperation(
        atomRange: Range<Int>,
        snapshot: TranscriptSnapshot
    ) -> SourceEditOperation? {
        guard let firstIndex = atomRange.first,
              let lastIndex = atomRange.last else { return nil }
        let first = snapshot.atoms[firstIndex]
        let last = snapshot.atoms[lastIndex]
        let startsSentence = isSentenceStart(first, in: snapshot)
        var location = first.range.location
        var end = NSMaxRange(last.range)
        var replacement = ""

        if lastIndex + 1 < snapshot.atoms.count {
            let nextAtom = snapshot.atoms[lastIndex + 1]
            let gap = snapshot.gaps[lastIndex + 1]
            var repairedGap = removingOrphanedLeadingSeparator(from: gap.text)
            if !containsLineBreak(repairedGap),
               repairedGap.allSatisfy(\.isWhitespace) {
                repairedGap = ""
            }
            if !startsSentence,
               containsLineBreak(repairedGap),
               firstIndex > 0,
               canConsumePreviousGap(snapshot.gaps[firstIndex].text) {
                location = snapshot.gaps[firstIndex].range.location
            }
            end = NSMaxRange(gap.range)
            replacement = repairedGap

            if startsSentence,
               canCapitalize(nextAtom),
               !snapshot.isProtected(nextAtom.range) {
                end = NSMaxRange(nextAtom.range)
                replacement += capitalizedFirstLetter(nextAtom.surface)
            }
        } else {
            let trailingGap = snapshot.gaps[lastIndex + 1]
            if snapshot.atoms.count == atomRange.count {
                location = 0
                end = NSMaxRange(trailingGap.range)
            } else if firstIndex > 0,
                      canConsumePreviousGap(snapshot.gaps[firstIndex].text) {
                location = snapshot.gaps[firstIndex].range.location
                end = NSMaxRange(last.range)
            } else if trailingGap.text.allSatisfy({ $0.isWhitespace || ".,;:!?—-".contains($0) }) {
                end = NSMaxRange(trailingGap.range)
            }
        }

        let range = NSRange(location: location, length: end - location)
        // The draft may include an adjacent punctuation gap or capitalization
        // target that is protected even though every hesitation atom is safe.
        // The bundle builder validates lexical parents and derived repairs
        // independently, so do not let an unsafe child suppress a safe,
        // mandatory lexical deletion.
        guard atomRange.allSatisfy({
            snapshot.atoms.indices.contains($0)
                && !snapshot.isProtected(snapshot.atoms[$0].range)
        }), let expected = snapshot.text(in: range) else { return nil }
        let surfaces = snapshot.atoms[atomRange].map(\.normalized)
        let canonical = surfaces.compactMap { token -> String? in
            switch hesitationEvidence(token) {
            case .exactHesitation(let value), .elongatedHesitation(let value): return value
            default: return nil
            }
        }
        let evidence: SourceEditEvidence = canonical.count == 1
            ? (hesitationEvidence(surfaces[0]) ?? .exactHesitation(canonical: surfaces[0]))
            : .hesitationCluster(canonicals: canonical)
        return SourceEditOperation(
            snapshotID: snapshot.id,
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: .mandatoryHesitation,
            disposition: .mandatory,
            sourceRange: range,
            expectedSource: expected,
            replacement: replacement,
            evidence: evidence,
            atomIndices: Array(atomRange)
        )
    }

    private func isLiteralReference(_ atomIndex: Int, in snapshot: TranscriptSnapshot) -> Bool {
        guard snapshot.atoms.indices.contains(atomIndex) else { return false }
        // Literal requests are source spans, not bag-of-words context. The
        // protected-span analyzer binds the requested token itself; treating
        // any earlier word such as "term" as a sentence-wide veto creates
        // unrelated hesitation/repetition false negatives.
        return snapshot.isProtected(snapshot.atoms[atomIndex].range)
    }

    private func isMeasurementUnit(_ atomIndex: Int, in snapshot: TranscriptSnapshot) -> Bool {
        let atom = snapshot.atoms[atomIndex]
        guard atom.normalized == "um", atomIndex > 0 else { return false }
        let previous = snapshot.atoms[atomIndex - 1]
        return previous.surface.allSatisfy(\.isNumber)
            && snapshot.gaps[atomIndex].text.allSatisfy(\.isWhitespace)
    }

    private func isSentenceStart(
        _ atom: TranscriptSnapshot.Atom,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard atom.index > 0 else { return true }
        return containsSentenceBoundary(snapshot.gaps[atom.index].text)
    }

    private func isRemovableDiscourseSentencePrefix(
        endingAt index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.atoms.indices.contains(index),
              !isSentenceStart(snapshot.atoms[index], in: snapshot) else {
            return false
        }
        var start = index
        while start > 0,
              !containsSentenceBoundary(snapshot.gaps[start].text) {
            start -= 1
        }
        guard start < index else { return false }
        return (start...index).allSatisfy { atomIndex in
            let atom = snapshot.atoms[atomIndex]
            return Self.sentencePrefixDiscourseTerms.contains(atom.normalized)
                && !snapshot.isProtected(atom.range)
                && !isLiteralReference(atomIndex, in: snapshot)
        }
    }

    private func isOnlyPunctuationAndWhitespace(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            $0.properties.isWhitespace || CharacterSet.punctuationCharacters.contains($0)
        }
    }

    private func removingOrphanedLeadingSeparator(from gap: String) -> String {
        guard !gap.isEmpty else { return gap }
        let nsGap = gap as NSString
        let expression = try! NSRegularExpression(
            pattern: #"^[ \t]*[,;:—-]+[ \t]*"#
        )
        return expression.stringByReplacingMatches(
            in: gap,
            range: NSRange(location: 0, length: nsGap.length),
            withTemplate: ""
        )
    }

    private func canConsumePreviousGap(_ gap: String) -> Bool {
        !containsLineBreak(gap)
            && gap.allSatisfy { $0.isWhitespace || ",;:—-".contains($0) }
    }

    /// Mandatory repetition cleanup is deliberately limited to plain
    /// whitespace-delimited ASR echoes. Punctuation-delimited repetition can
    /// encode emphasis, a quoted/literal echo, or intentional cadence and is
    /// therefore preserved for semantic review instead of being deleted by
    /// the host analyzer.
    private func isUnpunctuatedRepetitionGap(_ gap: String) -> Bool {
        !gap.isEmpty
            && !containsLineBreak(gap)
            && gap.allSatisfy(\.isWhitespace)
    }

    /// A bare hesitation-shaped token can also be a malformed or incomplete
    /// technical term when it is embedded directly after an identifier. A
    /// comma/dash makes the acoustic hesitation structurally explicit; plain
    /// whitespace on both sides does not, so preserve that ambiguous form.
    private func isAmbiguousHesitationAfterProtectedIdentifier(
        _ atomIndex: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard atomIndex > 0,
              atomIndex + 1 < snapshot.atoms.count,
              isUnpunctuatedRepetitionGap(snapshot.gaps[atomIndex].text),
              isUnpunctuatedRepetitionGap(snapshot.gaps[atomIndex + 1].text)
        else { return false }

        let next = snapshot.atoms[atomIndex + 1].normalized
        guard !Self.discourseConnectors.contains(next),
              !Self.hesitationBoundaryFollowers.contains(next),
              !Self.likelyVerbs.contains(next) else { return false }

        let previousRange = snapshot.atoms[atomIndex - 1].range
        return snapshot.protectedSpans.contains {
            $0.kind == .identifier
                && NSIntersectionRange($0.range, previousRange).length > 0
        }
    }

    private func containsLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value == 10 || $0.value == 13 }
    }

    private func containsSentenceBoundary(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            $0.value == 10 || $0.value == 13 || ".!?".unicodeScalars.contains($0)
        }
    }

    private func canCapitalize(_ atom: TranscriptSnapshot.Atom) -> Bool {
        guard let first = atom.surface.first,
              first.isLowercase else { return false }
        return !atom.surface.dropFirst().contains(where: \.isUppercase)
    }

    private func capitalizedFirstLetter(_ text: String) -> String {
        guard let first = text.first else { return text }
        return String(first).uppercased() + text.dropFirst()
    }

    private func isParenthetical(
        _ atom: TranscriptSnapshot.Atom,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        let before = snapshot.gaps[atom.index].text
        let after = snapshot.gaps[atom.index + 1].text
        return before.contains(",") && after.contains(",")
            || before.contains("—") || after.contains("—")
    }

    private func hasTrailingDiscourseDelimiter(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.gaps.indices.contains(index + 1) else { return false }
        let gap = snapshot.gaps[index + 1].text
        return !containsLineBreak(gap)
            && gap.contains(where: { ",;:—–".contains($0) })
    }

    private func isLiteralLikeImperative(_ index: Int, in snapshot: TranscriptSnapshot) -> Bool {
        guard index + 1 < snapshot.atoms.count else { return false }
        let next = snapshot.atoms[index + 1].normalized
        if ["comment", "post", "subscribe"].contains(next) { return true }
        return next == "this"
            && index + 2 < snapshot.atoms.count
            && snapshot.atoms[index + 2].normalized == "post"
    }

    private func isTerminalDiscourseAtom(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard index == snapshot.atoms.indices.last else { return false }
        return snapshot.gaps[index + 1].text.allSatisfy {
            $0.isWhitespace || $0.isPunctuation
        }
    }

    private func isTerminalLike(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        snapshot.gaps.indices.contains(index + 1)
            && containsSentenceBoundary(snapshot.gaps[index + 1].text)
    }

    private func overlapsCorrectionCue(
        _ range: NSRange,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        let fullRange = NSRange(
            location: 0,
            length: (snapshot.text as NSString).length
        )
        return Self.correctionPattern.matches(
            in: snapshot.text,
            range: fullRange
        ).contains {
            NSIntersectionRange($0.range, range).length > 0
        }
    }

    private func hasClauseScopedExampleAnchor(
        around index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        let anchors: Set<String> = [
            "example", "examples", "exemplify", "instance"
        ]
        var lowerBound = index
        let minimum = max(0, index - 4)
        while lowerBound > minimum {
            let gap = snapshot.gaps[lowerBound].text
            if containsExampleSegmentBoundary(gap) { break }
            lowerBound -= 1
        }
        var upperBound = index + 1
        let maximum = min(snapshot.atoms.count, index + 5)
        while upperBound < maximum {
            let gap = snapshot.gaps[upperBound].text
            if containsExampleSegmentBoundary(gap) { break }
            upperBound += 1
        }
        return snapshot.atoms[lowerBound..<upperBound].contains {
            anchors.contains($0.normalized)
        }
    }

    /// Sentence-initial `like` is highly ambiguous. Offer it only when the
    /// source contains an immediate discourse separator (`Like, I ...`). Bare
    /// forms remain source because they commonly introduce comparisons,
    /// examples, references, or approximations (`Like Swift`, `Like I said`,
    /// `Like 50 users`).
    private func isExplicitSentenceInitialDiscourseLike(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.gaps.indices.contains(index + 1) else { return false }
        let followingGap = snapshot.gaps[index + 1].text
        return followingGap.contains(",") || followingGap.contains(";")
    }

    private func isClearlyLexicalLike(previous: String?, next: String?) -> Bool {
        previous.map(Self.examplePredecessors.contains) == true
            || next == "button"
            || next?.first?.isNumber == true
    }

    /// A comma before `like` does not by itself make the token removable. A
    /// following plain-whitespace nominal/appositive is a comparison or
    /// example; a comma immediately after `like`, or an uncertainty/adverbial
    /// bridge, remains eligible for independent semantic review.
    private func isCommaIntroducedNominalLikeComplement(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard index > 0,
              index + 1 < snapshot.atoms.count,
              snapshot.gaps[index].text.contains(","),
              isPlainWhitespace(snapshot.gaps[index + 1].text) else {
            return false
        }
        let next = snapshot.atoms[index + 1].normalized
        let uncertainty: Set<String> = [
            "about", "almost", "approximately", "around", "maybe", "nearly",
            "perhaps", "possibly", "probably", "roughly"
        ]
        guard !uncertainty.contains(next),
              !next.hasSuffix("ly") else { return false }
        return ["a", "an"].contains(next)
            || snapshot.isProtected(snapshot.atoms[index + 1].range)
            || snapshot.gaps[index + 2].text.contains(",")
    }

    private func isPronounInfinitiveLikeComplement(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        let pronoun = index + 1
        let infinitive = index + 2
        guard snapshot.atoms.indices.contains(infinitive),
              isPlainWhitespace(snapshot.gaps[pronoun].text),
              isPlainWhitespace(snapshot.gaps[infinitive].text) else {
            return false
        }
        return Self.objectPronouns.contains(
            snapshot.atoms[pronoun].normalized
        ) && snapshot.atoms[infinitive].normalized == "to"
    }

    private func isDemonstrativeAuxiliaryLikeComplement(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        let demonstrative = index + 1
        let auxiliary = index + 2
        guard snapshot.atoms.indices.contains(auxiliary),
              isPlainWhitespace(snapshot.gaps[demonstrative].text),
              isPlainWhitespace(snapshot.gaps[auxiliary].text) else {
            return false
        }
        return ["this", "that", "these", "those"].contains(
            snapshot.atoms[demonstrative].normalized
        ) && Self.modalOrAuxiliaryHeads.contains(
            snapshot.atoms[auxiliary].normalized
        )
    }

    /// Comparison and preference predecessors are semantic hints, not host
    /// proof that `like` is lexical. Preserve only locally provable nominal or
    /// clausal complements; ambiguous bare clause heads remain available to
    /// the independent selector and verifier.
    private func isWhitespaceBoundedGovernedLikeComplement(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard index > 0,
              index + 1 < snapshot.atoms.count,
              isPlainWhitespace(snapshot.gaps[index].text),
              isPlainWhitespace(snapshot.gaps[index + 1].text) else {
            return false
        }
        let previous = snapshot.atoms[index - 1].normalized
        let nextIndex = index + 1
        if Self.comparisonPredecessors.contains(previous)
            || Self.copularGovernors.contains(previous) {
            if isProtectedIdentifierFollowedByClauseHead(
                nextIndex,
                in: snapshot
            ) {
                return false
            }
            return isNominalComplementHead(nextIndex, in: snapshot)
                || isPronounLedClauseHead(nextIndex, in: snapshot)
                || isNonfiniteComplementHead(nextIndex, in: snapshot)
                || isModalClauseHead(nextIndex, in: snapshot)
        }
        if Self.preferencePredecessors.contains(previous) {
            // Subject + `like` + an otherwise unclassified bare predicate is
            // deliberately left for selector/verifier review. Determiners,
            // objects, and nonfinite complements are locally proven lexical
            // preference uses and stay out of the optional ledger.
            return isNominalComplementHead(nextIndex, in: snapshot)
                || isObjectPronounComplementHead(nextIndex, in: snapshot)
                || isNonfiniteComplementHead(nextIndex, in: snapshot)
                || (Self.modalOrAuxiliaryHeads.contains(previous)
                    && (isPronounLedClauseHead(nextIndex, in: snapshot)
                        || isModalClauseHead(nextIndex, in: snapshot)))
        }
        return false
    }

    private func isProtectedIdentifierFollowedByClauseHead(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.atoms.indices.contains(index),
              let identifier = snapshot.protectedSpans.first(where: {
                  $0.kind == .identifier
                      && NSIntersectionRange(
                          $0.range,
                          snapshot.atoms[index].range
                      ).length > 0
              }) else { return false }
        let following = index + 1
        guard snapshot.atoms.indices.contains(following),
              isPlainWhitespace(snapshot.gaps[following].text),
              NSIntersectionRange(
                  identifier.range,
                  snapshot.atoms[following].range
              ).length == 0 else { return false }
        return true
    }

    private func isNegationScopedNominalComparison(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard index > 0,
              index + 1 < snapshot.atoms.count,
              isPlainWhitespace(snapshot.gaps[index].text),
              isPlainWhitespace(snapshot.gaps[index + 1].text)
        else { return false }

        let negators: Set<String> = [
            "can't", "cannot", "didn't", "doesn't", "don't", "isn't",
            "never", "no", "not", "wasn't", "weren't", "won't", "wouldn't"
        ]
        let minimum = max(0, index - 4)
        var cursor = index
        var foundNegator = false
        var foundComparisonGovernor = false
        while cursor > minimum {
            if containsHardClauseBoundary(snapshot.gaps[cursor].text) { break }
            cursor -= 1
            let token = snapshot.atoms[cursor].normalized
            foundNegator = foundNegator || negators.contains(token)
            foundComparisonGovernor = foundComparisonGovernor
                || Self.comparisonPredecessors.contains(token)
        }
        let previous = snapshot.atoms[index - 1].normalized
        if negators.contains(previous) {
            // An immediate, unpunctuated negator proves a lexical scope even
            // when the following nominal is not in a closed word list.
            return true
        }
        guard foundNegator && foundComparisonGovernor else { return false }
        let following = snapshot.atoms[index + 1].normalized
        // A past/participial bare head is plausibly a finite reported clause;
        // keep it available to selector/verifier review instead of treating
        // clause-local negation as conclusive comparison evidence.
        return !following.hasSuffix("ed")
            && !Self.likelyVerbs.contains(following)
    }

    private func isNominalComplementHead(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.atoms.indices.contains(index) else { return false }
        let atom = snapshot.atoms[index]
        if Self.subjectPronouns.contains(atom.normalized),
           !Self.objectPronouns.contains(atom.normalized) {
            return false
        }
        if Self.nominalDeterminers.contains(atom.normalized)
            || Self.objectPronouns.contains(atom.normalized) { return true }
        if snapshot.isProtected(atom.range) { return true }
        guard let first = atom.surface.first else { return false }
        return first.isUppercase && !isSentenceStart(atom, in: snapshot)
    }

    private func isPronounLedClauseHead(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.atoms.indices.contains(index),
              Self.subjectPronouns.contains(snapshot.atoms[index].normalized)
        else { return false }
        let following = index + 1
        guard snapshot.atoms.indices.contains(following),
              isPlainWhitespace(snapshot.gaps[following].text) else {
            return false
        }
        return Self.modalOrAuxiliaryHeads.contains(
            snapshot.atoms[following].normalized
        ) || snapshot.atoms[following].normalized == "to"
    }

    private func isObjectPronounComplementHead(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.atoms.indices.contains(index) else { return false }
        return Self.objectPronouns.contains(snapshot.atoms[index].normalized)
    }

    private func isNonfiniteComplementHead(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.atoms.indices.contains(index) else { return false }
        let normalized = snapshot.atoms[index].normalized
        return normalized == "to"
            || (normalized.count > 4 && normalized.hasSuffix("ing"))
    }

    private func isModalClauseHead(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        snapshot.atoms.indices.contains(index)
            && Self.modalOrAuxiliaryHeads.contains(
                snapshot.atoms[index].normalized
            )
    }

    private func hasBoundedProtectedLikeComplement(
        after index: Int,
        in snapshot: TranscriptSnapshot,
        includeTechnicalIdentifiers: Bool = false
    ) -> Bool {
        let allowedProtectedComplementKinds: Set<ProtectedTranscriptSpanKind> = [
            .code, .commandFlag, .email, .path, .placeholder, .quotation, .url
        ]
        func kindsAt(_ atomIndex: Int) -> Set<ProtectedTranscriptSpanKind> {
            guard snapshot.atoms.indices.contains(atomIndex) else { return [] }
            let atomRange = snapshot.atoms[atomIndex].range
            return Set(snapshot.protectedSpans.compactMap {
                guard (allowedProtectedComplementKinds.contains($0.kind)
                        || (includeTechnicalIdentifiers && $0.kind == .identifier)),
                      NSIntersectionRange($0.range, atomRange).length > 0 else {
                    return nil
                }
                return $0.kind
            })
        }

        let direct = index + 1
        guard snapshot.atoms.indices.contains(direct),
              !containsHardClauseBoundary(snapshot.gaps[direct].text) else {
            return false
        }
        let directKinds = kindsAt(direct)
        if !directKinds.isEmpty, !directKinds.contains(.identifier) {
            return true
        }

        let bridged = direct + 1
        let bridgedGapIsLocalLiteralOpening: Bool = {
            guard snapshot.gaps.indices.contains(bridged) else { return false }
            let gap = snapshot.gaps[bridged].text
            return !containsHardClauseBoundary(gap) && gap.allSatisfy {
                $0.isWhitespace || "<`{[(\"'".contains($0)
            }
        }()
        guard snapshot.atoms.indices.contains(bridged),
              isPlainWhitespace(snapshot.gaps[direct].text),
              bridgedGapIsLocalLiteralOpening else {
            return false
        }
        let bridgedKinds = kindsAt(bridged)
        guard !bridgedKinds.isEmpty else { return false }
        if Self.nominalDeterminers.contains(snapshot.atoms[direct].normalized) {
            return true
        }
        // Strong literal delimiters may be introduced by one lexical bridge
        // (for example an imperative before a placeholder). Generic technical
        // identifiers deliberately do not get this wider proximity rule.
        return snapshot.gaps[index].text.contains(",")
            && !bridgedKinds.contains(.identifier)
    }

    /// A coordinated series shares meaning across its members. If one member
    /// has a bounded protected complement, preserve every `like` in the same
    /// coordinated clause, including a terminal uncertainty member. Strong
    /// clause boundaries keep unrelated candidates independent.
    private func hasClauseBoundedCoordinatedExampleSeries(
        containing index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        var lowerBound = index
        while lowerBound > 0,
              !containsHardClauseBoundary(snapshot.gaps[lowerBound].text) {
            lowerBound -= 1
        }
        var upperBound = index + 1
        while upperBound < snapshot.atoms.count,
              !containsHardClauseBoundary(snapshot.gaps[upperBound].text) {
            upperBound += 1
        }
        let members = snapshot.atoms[lowerBound..<upperBound].filter {
            $0.normalized == "like"
                && !snapshot.isProtected($0.range)
                && !isLiteralReference($0.index, in: snapshot)
        }
        guard members.count >= 2,
              let memberOffset = members.firstIndex(where: {
                  $0.index == index
              }) else { return false }

        func isExplicitListLink(left: Int, right: Int) -> Bool {
            guard left < right,
                  !((left + 1)...right).contains(where: {
                      containsHardClauseBoundary(snapshot.gaps[$0].text)
                  }) else { return false }
            let between = snapshot.atoms[(left + 1)..<right]
            for offset in between.indices {
                guard Self.subjectPronouns.contains(
                    snapshot.atoms[offset].normalized
                ) else { continue }
                let following = offset + 1
                if following < right,
                   Self.modalOrAuxiliaryHeads.contains(
                       snapshot.atoms[following].normalized
                   ) || Self.likelyVerbs.contains(
                       snapshot.atoms[following].normalized
                   ) {
                    return false
                }
            }
            let hasCoordinator = between.contains {
                $0.normalized == "and" || $0.normalized == "or"
            }
            let leftHasDeterminerBoundTechnicalComplement: Bool = {
                let determiner = left + 1
                let technical = left + 2
                guard snapshot.atoms.indices.contains(technical),
                      Self.nominalDeterminers.contains(
                          snapshot.atoms[determiner].normalized
                      ) else { return false }
                return snapshot.protectedSpans.contains {
                    $0.kind == .identifier
                        && NSIntersectionRange(
                            $0.range,
                            snapshot.atoms[technical].range
                        ).length > 0
                }
            }()
            return hasCoordinator
                || snapshot.gaps[right].text.contains(",")
                || (leftHasDeterminerBoundTechnicalComplement
                    && right - left <= 4)
        }

        var componentStart = memberOffset
        while componentStart > 0,
              isExplicitListLink(
                  left: members[componentStart - 1].index,
                  right: members[componentStart].index
              ) {
            componentStart -= 1
        }
        var componentEnd = memberOffset + 1
        while componentEnd < members.count,
              isExplicitListLink(
                  left: members[componentEnd - 1].index,
                  right: members[componentEnd].index
              ) {
            componentEnd += 1
        }
        let component = members[componentStart..<componentEnd]
        return component.count >= 2 && component.contains {
            hasBoundedProtectedLikeComplement(
                after: $0.index,
                in: snapshot,
                includeTechnicalIdentifiers: true
            )
        }
    }

    private func containsExampleSegmentBoundary(_ gap: String) -> Bool {
        containsHardClauseBoundary(gap)
            || gap.contains(where: { ",".contains($0) })
    }

    private func containsHardClauseBoundary(_ gap: String) -> Bool {
        containsSentenceBoundary(gap)
            || gap.contains(where: { ":;-‐‑‒–—".contains($0) })
    }

    private func isPlainWhitespace(_ gap: String) -> Bool {
        !gap.isEmpty
            && !containsLineBreak(gap)
            && gap.allSatisfy(\.isWhitespace)
    }

    private func isBoundedNumericLike(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        let bridges: Set<String> = [
            "a", "about", "almost", "an", "approximately", "around",
            "am", "are", "be", "been", "being", "can", "could", "did",
            "do", "does", "had", "has", "have", "he", "i", "is", "it",
            "may", "might", "must", "nearly", "roughly", "shall", "she",
            "should", "some", "the", "they", "was", "we", "were", "will",
            "would", "you"
        ]
        let numberWords: Set<String> = [
            "hundred", "thousand", "million", "billion", "trillion"
        ]
        func isNumeric(_ atomIndex: Int) -> Bool {
            let atom = snapshot.atoms[atomIndex]
            let isProtectedNumber = snapshot.protectedSpans.contains {
                $0.kind == .number
                    && NSIntersectionRange($0.range, atom.range).length > 0
            }
            return isProtectedNumber
                || atom.surface.first?.isNumber == true
                || numberWords.contains(atom.normalized)
        }

        var cursor = index + 1
        var bridgeCount = 0
        while snapshot.atoms.indices.contains(cursor), bridgeCount <= 2 {
            let gap = snapshot.gaps[cursor].text
            guard !containsHardClauseBoundary(gap),
                  isPlainWhitespace(gap) else { return false }
            if isNumeric(cursor) { return true }
            guard bridgeCount < 2,
                  (bridges.contains(snapshot.atoms[cursor].normalized)
                    || Self.nominalDeterminers.contains(
                        snapshot.atoms[cursor].normalized
                    )) else {
                return false
            }
            bridgeCount += 1
            cursor += 1
        }
        return false
    }

    private func isClearlyLexicalSo(
        at index: Int,
        next: String?,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard let next else { return false }
        if containsSentenceBoundary(snapshot.gaps[index + 1].text) {
            return false
        }
        if next == "that" { return true }
        if isSentenceStart(snapshot.atoms[index], in: snapshot) {
            return false
        }
        let previous = index > 0
            ? snapshot.atoms[index - 1].normalized
            : nil
        let before = snapshot.gaps[index].text
        let after = snapshot.gaps[index + 1].text
        if isPlainWhitespace(after) {
            if isPlainWhitespace(before),
               Self.subjectPronouns.contains(next)
                    || Self.nominalDeterminers.contains(next) {
                return true
            }
            if before.contains(","),
               !isInterjectionLinkedSo(previous: previous, next: next) {
                let lowerBound = max(0, index - 2)
                if snapshot.atoms[lowerBound..<index].contains(where: {
                    snapshot.isProtected($0.range)
                }) {
                    return true
                }
            }
        }
        return next.hasSuffix("ly")
            || ["few", "little", "many", "much", "very"].contains(next)
    }

    private func isStrandedLike(previous: String?, next: String?) -> Bool {
        guard !isClearlyLexicalLike(previous: previous, next: next) else { return false }
        if previous.map(Self.discourseConnectors.contains) == true { return true }
        if ["at", "for", "from", "in", "of", "on", "to", "with"].contains(previous),
           next != nil {
            return true
        }
        return false
    }

    private func isInterjectionLinkedSo(previous: String?, next: String?) -> Bool {
        guard let previous, let next else { return false }
        return ["okay", "well", "yeah"].contains(previous)
            && ["he", "i", "it", "she", "they", "we", "you"].contains(next)
    }

    /// `uh-huh`/`uh huh` acknowledgements and `uh-uh` negations are lexical
    /// conversational particles, not removable acoustic hesitation. Commas or
    /// sentence boundaries intentionally break the particle so repeated filler
    /// such as `uh, uh, continue` remains eligible.
    private func isBoundedUhParticle(
        _ index: Int,
        in snapshot: TranscriptSnapshot
    ) -> Bool {
        guard snapshot.atoms.indices.contains(index),
              snapshot.atoms[index].normalized == "uh" else { return false }

        func isJoiner(_ gap: String) -> Bool {
            !gap.isEmpty
                && !containsLineBreak(gap)
                && gap.allSatisfy {
                    $0.isWhitespace || "-‐‑‒–—".contains($0)
                }
        }

        if index + 1 < snapshot.atoms.count,
           ["huh", "uh"].contains(snapshot.atoms[index + 1].normalized),
           isJoiner(snapshot.gaps[index + 1].text) {
            return true
        }
        if index > 0,
           snapshot.atoms[index - 1].normalized == "uh",
           isJoiner(snapshot.gaps[index].text) {
            return true
        }
        return false
    }

    private func correctionSpanLength(
        before precedingEnd: Int,
        replacementStart: Int,
        maximum: Int,
        atoms: [TranscriptSnapshot.Atom],
        strongCue: Bool,
        mode: SemanticEditingMode
    ) -> Int? {
        var best: (length: Int, matches: Int, mismatches: Int)?
        for length in 1...maximum {
            let old = atoms[(precedingEnd - length)..<precedingEnd].map(\.normalized)
            let new = atoms[replacementStart..<(replacementStart + length)].map(\.normalized)
            let matches = zip(old, new).filter { $0 == $1 }.count
            let mismatches = length - matches
            let numericReplacement = zip(old, new).contains {
                $0.allSatisfy(\.isNumber) && $1.allSatisfy(\.isNumber) && $0 != $1
            }
            guard matches > 0 || numericReplacement || (strongCue && length == 1) else { continue }
            if best == nil || matches > best!.matches
                || (matches == best!.matches && length > best!.length) {
                best = (length, matches, mismatches)
            }
        }
        if mode == .creativeProse, !strongCue { return nil }
        // Weak conversational cues (for example `actually` or an apology)
        // prove a bounded replacement only when the aligned phrases differ in
        // one position. Rejecting the chosen wider span is intentional: a
        // coincidental one-token suffix must not be retried as a smaller edit.
        if let best, !strongCue, best.mismatches > 1 { return nil }
        return best?.length
    }

    private func deletionOperation(
        kind: SourceEditOperationKind,
        atomRange: Range<Int>,
        evidence: SourceEditEvidence,
        snapshot: TranscriptSnapshot
    ) -> SourceEditOperation? {
        guard let baseRange = snapshot.range(covering: atomRange),
              let firstIndex = atomRange.first,
              let lastIndex = atomRange.last else { return nil }
        var range = baseRange
        var replacement = ""

        if kind == .exactRepetition,
           firstIndex > 0,
           canConsumePreviousGap(snapshot.gaps[firstIndex].text) {
            range = NSRange(
                location: snapshot.gaps[firstIndex].range.location,
                length: NSMaxRange(baseRange) - snapshot.gaps[firstIndex].range.location
            )
        } else if kind == .optionalDiscourse,
                  lastIndex + 1 < snapshot.atoms.count {
            let atom = snapshot.atoms[firstIndex]
            let nextAtom = snapshot.atoms[lastIndex + 1]
            let followingGap = snapshot.gaps[lastIndex + 1]
            var repairedGap = removingOrphanedLeadingSeparator(from: followingGap.text)
            if !containsLineBreak(repairedGap), repairedGap.allSatisfy(\.isWhitespace) {
                repairedGap = ""
            }
            range.length = NSMaxRange(followingGap.range) - range.location
            replacement = repairedGap
            if isSentenceStart(atom, in: snapshot),
               canCapitalize(nextAtom),
               !snapshot.isProtected(nextAtom.range) {
                range.length = NSMaxRange(nextAtom.range) - range.location
                replacement += capitalizedFirstLetter(nextAtom.surface)
            }
        } else if kind == .optionalDiscourse,
                  firstIndex > 0,
                  canConsumePreviousGap(snapshot.gaps[firstIndex].text) {
            range = NSRange(
                location: snapshot.gaps[firstIndex].range.location,
                length: NSMaxRange(baseRange) - snapshot.gaps[firstIndex].range.location
            )
        }

        guard !snapshot.isProtected(range),
              let expected = snapshot.text(in: range) else { return nil }
        return SourceEditOperation(
            snapshotID: snapshot.id,
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: kind,
            sourceRange: range,
            expectedSource: expected,
            replacement: replacement,
            evidence: evidence,
            atomIndices: Array(atomRange)
        )
    }

    private func operationBundles(
        _ operations: [SourceEditOperation],
        snapshot: TranscriptSnapshot
    ) -> (primary: [SourceEditOperation], derived: [SourceEditOperation]) {
        var primary: [SourceEditOperation] = []
        var derived: [SourceEditOperation] = []
        for operation in operations {
            switch operation.kind {
            case .mandatoryHesitation, .optionalDiscourse, .exactRepetition:
                let bundle = lexicalDeletionBundle(operation, snapshot: snapshot)
                primary.append(contentsOf: bundle.primary)
                derived.append(contentsOf: bundle.derived)
            case .abandonedStart:
                let bundle = abandonedStartBundle(operation, snapshot: snapshot)
                primary.append(contentsOf: bundle.primary)
                derived.append(contentsOf: bundle.derived)
            default:
                let bundle = capitalizationBundle(operation, snapshot: snapshot)
                primary.append(contentsOf: bundle.primary)
                derived.append(contentsOf: bundle.derived)
            }
        }
        return (primary, derived)
    }

    /// Keeps the model-selectable false-start clause lexical. The dash and
    /// surrounding whitespace are deterministic host repair activated only
    /// when the parent clause deletion is selected.
    private func abandonedStartBundle(
        _ operation: SourceEditOperation,
        snapshot: TranscriptSnapshot
    ) -> (primary: [SourceEditOperation], derived: [SourceEditOperation]) {
        guard let lastAtomIndex = operation.atomIndices.last,
              snapshot.atoms.indices.contains(lastAtomIndex),
              snapshot.gaps.indices.contains(lastAtomIndex + 1) else {
            return ([operation], [])
        }
        let followingGap = snapshot.gaps[lastAtomIndex + 1]
        guard NSMaxRange(operation.sourceRange)
                == NSMaxRange(snapshot.atoms[lastAtomIndex].range),
              followingGap.text.contains(where: { "-‐‑‒–—".contains($0) }),
              canConsumePreviousGap(followingGap.text),
              !snapshot.isProtected(followingGap.range) else {
            return ([operation], [])
        }

        let bundleID = SourceEditBundleIdentity.lexicalParent(
            snapshotSourceSHA256: operation.snapshotSourceSHA256
                ?? snapshot.sourceSHA256,
            snapshotGlossarySHA256: operation.snapshotGlossarySHA256
                ?? snapshot.effectGlossarySHA256,
            kind: operation.kind,
            disposition: operation.disposition,
            sourceRange: operation.sourceRange,
            expectedSource: operation.expectedSource,
            replacement: operation.replacement
        )
        let parent = SourceEditOperation(
            snapshotID: operation.snapshotID,
            snapshotSourceSHA256: operation.snapshotSourceSHA256,
            snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
            kind: operation.kind,
            disposition: operation.disposition,
            sourceRange: operation.sourceRange,
            expectedSource: operation.expectedSource,
            replacement: operation.replacement,
            evidence: operation.evidence,
            atomIndices: operation.atomIndices,
            bundleID: bundleID
        )
        let gapRepair = SourceEditOperation(
            snapshotID: operation.snapshotID,
            snapshotSourceSHA256: operation.snapshotSourceSHA256,
            snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
            kind: .boundedNormalization,
            disposition: operation.disposition,
            sourceRange: followingGap.range,
            expectedSource: followingGap.text,
            replacement: "",
            evidence: .boundedNormalization(
                source: followingGap.text,
                replacement: ""
            ),
            atomIndices: [],
            bundleID: bundleID,
            parentOperationID: parent.operationID,
            activation: .withParent
        )
        return ([parent], [gapRepair])
    }

    /// Converts a deletion draft into exact lexical parent effects and
    /// deterministic gap/capitalization children. A primary range never owns
    /// punctuation or whitespace, including internal gaps in a repeated run.
    private func lexicalDeletionBundle(
        _ operation: SourceEditOperation,
        snapshot: TranscriptSnapshot
    ) -> (primary: [SourceEditOperation], derived: [SourceEditOperation]) {
        let atomIndices = Array(Set(operation.atomIndices)).sorted().filter {
            snapshot.atoms.indices.contains($0)
                && !snapshot.isProtected(snapshot.atoms[$0].range)
        }
        guard !atomIndices.isEmpty else { return ([operation], []) }

        var primary: [SourceEditOperation] = []
        var primaryByAtom: [Int: SourceEditOperation] = [:]
        for atomIndex in atomIndices {
            let atom = snapshot.atoms[atomIndex]
            let evidence: SourceEditEvidence
            if operation.kind == .mandatoryHesitation {
                evidence = hesitationEvidence(atom.normalized) ?? operation.evidence
            } else {
                evidence = operation.evidence
            }
            let bundleID = SourceEditBundleIdentity.lexicalParent(
                snapshotSourceSHA256: operation.snapshotSourceSHA256
                    ?? snapshot.sourceSHA256,
                snapshotGlossarySHA256: operation.snapshotGlossarySHA256
                    ?? snapshot.effectGlossarySHA256,
                kind: operation.kind,
                disposition: operation.disposition,
                sourceRange: atom.range,
                expectedSource: atom.surface,
                replacement: ""
            )
            let lexical = SourceEditOperation(
                snapshotID: operation.snapshotID,
                snapshotSourceSHA256: operation.snapshotSourceSHA256,
                snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
                kind: operation.kind,
                disposition: operation.disposition,
                sourceRange: atom.range,
                expectedSource: atom.surface,
                replacement: "",
                evidence: evidence,
                atomIndices: [atomIndex],
                bundleID: bundleID
            )
            primary.append(lexical)
            primaryByAtom[atomIndex] = lexical
        }

        guard let firstIndex = atomIndices.first,
              let lastIndex = atomIndices.last,
              let firstPrimary = primaryByAtom[firstIndex],
              let lastPrimary = primaryByAtom[lastIndex] else {
            return (primary, [])
        }

        var derived: [SourceEditOperation] = []
        func appendGapRepair(
            gapIndex: Int,
            replacement: String,
            parent: SourceEditOperation
        ) {
            guard snapshot.gaps.indices.contains(gapIndex) else { return }
            let gap = snapshot.gaps[gapIndex]
            guard gap.text != replacement,
                  !snapshot.isProtected(gap.range) else { return }
            derived.append(SourceEditOperation(
                snapshotID: operation.snapshotID,
                snapshotSourceSHA256: operation.snapshotSourceSHA256,
                snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
                kind: .boundedNormalization,
                disposition: operation.disposition,
                sourceRange: gap.range,
                expectedSource: gap.text,
                replacement: replacement,
                evidence: .boundedNormalization(
                    source: gap.text,
                    replacement: replacement
                ),
                atomIndices: [],
                bundleID: parent.bundleID,
                parentOperationID: parent.operationID,
                activation: .withParent
            ))
        }
        func appendCapitalization(
            atomIndex: Int,
            parent: SourceEditOperation,
            activation: SourceEditActivation = .withParent
        ) {
            guard snapshot.atoms.indices.contains(atomIndex) else { return }
            let atom = snapshot.atoms[atomIndex]
            let capitalized = capitalizedFirstLetter(atom.surface)
            guard capitalized != atom.surface,
                  canCapitalize(atom),
                  !snapshot.isProtected(atom.range) else { return }
            derived.append(SourceEditOperation(
                snapshotID: operation.snapshotID,
                snapshotSourceSHA256: operation.snapshotSourceSHA256,
                snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
                kind: .capitalization,
                disposition: operation.disposition,
                sourceRange: atom.range,
                expectedSource: atom.surface,
                replacement: capitalized,
                evidence: .sentenceInitialCapitalization(atom: atom.surface),
                atomIndices: [atomIndex],
                bundleID: parent.bundleID,
                parentOperationID: parent.operationID,
                activation: activation
            ))
        }

        switch operation.kind {
        case .exactRepetition:
            // Each removed duplicate owns only its atom. Its preceding local
            // separator is deterministic, parent-activated host repair.
            for atomIndex in atomIndices {
                guard let parent = primaryByAtom[atomIndex],
                      atomIndex > 0,
                      canConsumePreviousGap(snapshot.gaps[atomIndex].text) else {
                    continue
                }
                appendGapRepair(
                    gapIndex: atomIndex,
                    replacement: "",
                    parent: parent
                )
            }

        case .optionalDiscourse:
            if lastIndex + 1 < snapshot.atoms.count {
                let followingGap = snapshot.gaps[lastIndex + 1]
                var repairedGap = removingOrphanedLeadingSeparator(
                    from: followingGap.text
                )
                if !containsLineBreak(repairedGap),
                   repairedGap.allSatisfy(\.isWhitespace) {
                    repairedGap = ""
                }
                appendGapRepair(
                    gapIndex: lastIndex + 1,
                    replacement: repairedGap,
                    parent: lastPrimary
                )
                if isSentenceStart(snapshot.atoms[firstIndex], in: snapshot) {
                    appendCapitalization(
                        atomIndex: lastIndex + 1,
                        parent: lastPrimary
                    )
                } else if isRemovableDiscourseSentencePrefix(
                    endingAt: firstIndex,
                    in: snapshot
                ) {
                    appendCapitalization(
                        atomIndex: lastIndex + 1,
                        parent: lastPrimary,
                        activation: .withParentAfterSelectedSentencePrefix
                    )
                }
            } else if firstIndex > 0,
                      canConsumePreviousGap(snapshot.gaps[firstIndex].text) {
                appendGapRepair(
                    gapIndex: firstIndex,
                    replacement: "",
                    parent: firstPrimary
                )
            }

        case .mandatoryHesitation:
            // Internal cluster separators are individual derived members so
            // every primary effect remains an exact lexical atom.
            for atomIndex in atomIndices.dropFirst() {
                guard let parent = primaryByAtom[atomIndex] else { continue }
                appendGapRepair(
                    gapIndex: atomIndex,
                    replacement: "",
                    parent: parent
                )
            }

            let startsSentence = isSentenceStart(
                snapshot.atoms[firstIndex],
                in: snapshot
            )
            if lastIndex + 1 < snapshot.atoms.count {
                let followingGap = snapshot.gaps[lastIndex + 1]
                var repairedGap = removingOrphanedLeadingSeparator(
                    from: followingGap.text
                )
                if !containsLineBreak(repairedGap),
                   repairedGap.allSatisfy(\.isWhitespace) {
                    repairedGap = ""
                }
                if !startsSentence,
                   containsLineBreak(repairedGap),
                   firstIndex > 0,
                   canConsumePreviousGap(snapshot.gaps[firstIndex].text) {
                    appendGapRepair(
                        gapIndex: firstIndex,
                        replacement: "",
                        parent: firstPrimary
                    )
                }
                appendGapRepair(
                    gapIndex: lastIndex + 1,
                    replacement: repairedGap,
                    parent: lastPrimary
                )
                if startsSentence {
                    appendCapitalization(
                        atomIndex: lastIndex + 1,
                        parent: lastPrimary
                    )
                }
            } else if snapshot.atoms.count == atomIndices.count {
                appendGapRepair(
                    gapIndex: 0,
                    replacement: "",
                    parent: firstPrimary
                )
                appendGapRepair(
                    gapIndex: lastIndex + 1,
                    replacement: "",
                    parent: lastPrimary
                )
            } else if firstIndex > 0,
                      canConsumePreviousGap(snapshot.gaps[firstIndex].text) {
                appendGapRepair(
                    gapIndex: firstIndex,
                    replacement: "",
                    parent: firstPrimary
                )
            } else {
                let trailingGap = snapshot.gaps[lastIndex + 1]
                if trailingGap.text.allSatisfy({
                    $0.isWhitespace || ".,;:!?—-".contains($0)
                }) {
                    appendGapRepair(
                        gapIndex: lastIndex + 1,
                        replacement: "",
                        parent: lastPrimary
                    )
                }
            }

        default:
            break
        }
        return (primary, derived)
    }

    /// Retains the existing split for correction/abandoned-start drafts that
    /// include deterministic capitalization in their replacement. Those are
    /// bounded structural edits rather than lexical deletion candidates.
    private func capitalizationBundle(
        _ operation: SourceEditOperation,
        snapshot: TranscriptSnapshot
    ) -> (primary: [SourceEditOperation], derived: [SourceEditOperation]) {
        guard let lastOwnedAtom = operation.atomIndices.last,
              snapshot.atoms.indices.contains(lastOwnedAtom + 1) else {
            return ([operation], [])
        }
        let nextAtom = snapshot.atoms[lastOwnedAtom + 1]
        let capitalized = capitalizedFirstLetter(nextAtom.surface)
        guard capitalized != nextAtom.surface,
              NSMaxRange(operation.sourceRange) == NSMaxRange(nextAtom.range),
              operation.replacement.hasSuffix(capitalized),
              operation.expectedSource.hasSuffix(nextAtom.surface) else {
            return ([operation], [])
        }

        let primaryRange = NSRange(
            location: operation.sourceRange.location,
            length: nextAtom.range.location - operation.sourceRange.location
        )
        guard let primarySource = snapshot.text(in: primaryRange) else {
            return ([operation], [])
        }
        let replacementEnd = operation.replacement.index(
            operation.replacement.endIndex,
            offsetBy: -capitalized.count
        )
        let primaryReplacement = String(operation.replacement[..<replacementEnd])
        let bundleID = SourceStableIdentity.compactID(
            prefix: "bundle",
            canonicalID: SourceStableIdentity.digest(
                domain: SourceStableIdentity.bundleIdentityVersion,
                components: [
                "bounded-structural-parent",
                operation.snapshotSourceSHA256 ?? snapshot.sourceSHA256,
                operation.snapshotGlossarySHA256
                    ?? snapshot.effectGlossarySHA256,
                operation.kind.rawValue,
                operation.disposition.rawValue,
                String(primaryRange.location),
                String(primaryRange.length),
                SourceStableIdentity.rawSHA256(primarySource),
                SourceStableIdentity.rawSHA256(primaryReplacement),
                SourceEditActivation.independent.rawValue,
                SourceStableIdentity.effectCanonicalizerVersion
                ]
            )
        )
        let primaryOperation = SourceEditOperation(
            snapshotID: operation.snapshotID,
            snapshotSourceSHA256: operation.snapshotSourceSHA256,
            snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
            kind: operation.kind,
            disposition: operation.disposition,
            sourceRange: primaryRange,
            expectedSource: primarySource,
            replacement: primaryReplacement,
            evidence: operation.evidence,
            atomIndices: operation.atomIndices,
            bundleID: bundleID
        )
        let capitalization = SourceEditOperation(
            snapshotID: operation.snapshotID,
            snapshotSourceSHA256: operation.snapshotSourceSHA256,
            snapshotGlossarySHA256: operation.snapshotGlossarySHA256,
            kind: .capitalization,
            disposition: operation.disposition,
            sourceRange: nextAtom.range,
            expectedSource: nextAtom.surface,
            replacement: capitalized,
            evidence: .sentenceInitialCapitalization(atom: nextAtom.surface),
            atomIndices: [nextAtom.index],
            bundleID: bundleID,
            parentOperationID: primaryOperation.operationID,
            activation: .withParent
        )
        return ([primaryOperation], [capitalization])
    }

    private func isEnglish(_ locale: Locale) -> Bool {
        locale.language.languageCode?.identifier.lowercased() == "en"
    }
}

struct SourceEditCompletion: Sendable, Equatable {
    let residualMandatoryOperations: [SourceEditOperation]
    var isComplete: Bool { residualMandatoryOperations.isEmpty }
}

struct SourceEditCompletionChecker: Sendable {
    private let analyzer = SourceFirstEditAnalyzer()

    func check(
        _ text: String,
        mode: SemanticEditingMode,
        locale: Locale,
        removeFillerWords: Bool,
        glossaryTerms: [String] = []
    ) -> SourceEditCompletion {
        let candidates = analyzer.analyze(
            TranscriptSnapshot(text, glossaryTerms: glossaryTerms),
            mode: mode,
            locale: locale,
            removeFillerWords: removeFillerWords
        )
        return SourceEditCompletion(
            residualMandatoryOperations: candidates.all.filter(\.isMandatory)
        )
    }
}

enum SourceFormattingValidationError: Error, Sendable, Equatable {
    case ledgerFailure(SourceEditLedgerError)
    case atomChanged
    case protectedSpanChanged
    case unsafeGapContent
    case punctuationFlood
}

/// Validates punctuation/whitespace formatting around an already-approved
/// operation set. It does not authorize lexical rewriting.
struct SourceFormattingValidator: Sendable {
    func validate(
        candidate: String,
        source: TranscriptSnapshot,
        applying operations: [SourceEditOperation],
        glossaryTerms: [String] = []
    ) throws {
        let expectedText: String
        do {
            expectedText = try SourceEditLedger(snapshot: source).applying(operations)
        } catch let error as SourceEditLedgerError {
            throw SourceFormattingValidationError.ledgerFailure(error)
        }
        let sanitized = SourceGapFormattingSanitizer().sanitize(
            proposed: candidate,
            expected: expectedText,
            glossaryTerms: glossaryTerms
        )
        guard sanitized.rejections.isEmpty, sanitized.text == candidate else {
            switch sanitized.rejections.first?.code {
            case "format.lexicalAtomMismatch":
                throw SourceFormattingValidationError.atomChanged
            case "format.protectedLiteralChanged":
                throw SourceFormattingValidationError.protectedSpanChanged
            default:
                throw SourceFormattingValidationError.unsafeGapContent
            }
        }
    }
}
