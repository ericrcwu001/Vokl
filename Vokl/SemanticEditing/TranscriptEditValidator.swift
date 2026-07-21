import Foundation

enum TranscriptEditValidationError: Error, Sendable, Equatable {
    case emptyOutput
    case excessiveExpansion
    case protectedLiteralChanged(String)
    case protectedTermChanged(String)
    case unverifiedDeletion
    case excessiveNovelContent
    case likelyTruncated
    case likelyRefusal
    case unexpectedOutputLabel
    case likelyPromptResponse
    case unsafeSubstitution

    var description: String {
        switch self {
        case .emptyOutput: return "empty output"
        case .excessiveExpansion: return "excessive expansion"
        case .protectedLiteralChanged: return "protected literal changed"
        case .protectedTermChanged: return "protected semantic term changed"
        case .unverifiedDeletion: return "some suggested deletions could not be verified"
        case .excessiveNovelContent: return "new content was introduced"
        case .likelyTruncated: return "output appears truncated"
        case .likelyRefusal: return "output appears to be a refusal"
        case .unexpectedOutputLabel: return "output added a response label"
        case .likelyPromptResponse: return "output appears to answer the transcript"
        case .unsafeSubstitution: return "word substitution could not be verified"
        }
    }

    var logCode: String {
        switch self {
        case .emptyOutput: return "emptyOutput"
        case .excessiveExpansion: return "excessiveExpansion"
        case .protectedLiteralChanged: return "protectedLiteralChanged"
        case .protectedTermChanged: return "protectedTermChanged"
        case .unverifiedDeletion: return "unverifiedDeletion"
        case .excessiveNovelContent: return "excessiveNovelContent"
        case .likelyTruncated: return "likelyTruncated"
        case .likelyRefusal: return "likelyRefusal"
        case .unexpectedOutputLabel: return "unexpectedOutputLabel"
        case .likelyPromptResponse: return "likelyPromptResponse"
        case .unsafeSubstitution: return "unsafeSubstitution"
        }
    }
}

struct TranscriptEditValidationResult: Sendable, Equatable {
    let text: String
    let revertedChangeCount: Int
    let reasons: [TranscriptEditValidationError]
    let reasonCounts: [TranscriptEditValidationReasonCount]

    var wasSanitized: Bool { revertedChangeCount > 0 }
}

struct TranscriptEditValidationReasonCount: Sendable, Equatable {
    let reason: TranscriptEditValidationError
    let count: Int
}

struct TranscriptEditValidator: Sendable {
    private struct Token: Sendable, Equatable {
        let surface: String
        let normalized: String
        let range: NSRange
    }

    private struct Match: Sendable, Equatable {
        let source: Int
        let candidate: Int
    }

    private struct EditHunk: Sendable, Equatable {
        let sourceTokenRange: Range<Int>
        let candidateTokenRange: Range<Int>
        let sourceCharacterRange: NSRange
        let candidateCharacterRange: NSRange
    }

    private struct Analysis {
        let unsafeHunks: [(EditHunk, TranscriptEditValidationError)]
        let globalProtectionFailure: TranscriptEditValidationError?
    }

    private struct CorrectionSpan: Sendable, Equatable {
        let supersededRange: NSRange
        let replacementRange: NSRange
    }

    private struct SymbolAnchor: Equatable {
        let scalar: UInt32
        let previousToken: String?
        let nextToken: String?
    }

    private struct PunctuationStats {
        let count: Int
        let longestRun: Int
    }

    private enum ProvenEditKind: Sendable, Equatable {
        case explicitCorrection
        case fillerCleanup
        case repetitionCleanup
        case orthographicNormalization
        case numberFormatting
        case boundedNormalization
        case asrCorrection
    }

    private enum EditDisposition: Sendable, Equatable {
        case accept(ProvenEditKind)
        case reject(TranscriptEditValidationError)
    }

    private static let wordPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}_]+(?:['’][\p{L}\p{N}_]+)*"#
    )

    private static let generalCorrectionCuePattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:(?:no|actually|sorry|i\s+mean|rather)\b\s*[,;:—-]+|scratch\s+that\b\s*[,;:—-]+|correction\b\s*:)"#
    )

    private static let strictCorrectionCuePattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:scratch\s+that\b\s*[,;:—-]+|correction\b\s*:)"#
    )

    private static let semanticAnchorTerms: Set<String> = [
        "not", "never", "no", "without", "except", "unless", "none", "neither", "nor",
        "only", "all", "every", "each", "exactly", "must", "should", "shall",
        "required", "require", "requires", "cannot", "can’t", "can't", "can", "could",
        "may", "might", "would", "will", "won’t", "won't", "dont", "don't", "don’t",
        "doesnt", "doesn't", "doesn’t", "shouldnt", "shouldn't", "shouldn’t",
        "mustnt", "mustn't", "mustn’t"
    ]

    /// Uncertainty is meaning, not verbal clutter. These anchors prevent a
    /// cleanup candidate from silently turning a tentative statement into a
    /// confident one.
    private static let uncertaintyAnchorTerms: Set<String> = [
        "maybe", "perhaps", "possibly", "probably", "uncertain", "unsure"
    ]

    private static let perspectiveTerms: Set<String> = [
        "i", "me", "my", "mine", "we", "us", "our", "ours", "you", "your",
        "he", "him", "his", "she", "her", "hers", "they", "them", "their"
    ]

    private static let fillerTerms: Set<String> = [
        "um", "uh", "uhm", "erm", "er", "hmm"
    ]

    private static let fillerFollowingQuestionTerms: Set<String> = [
        "how", "what", "when", "where", "which", "who", "why", "whether"
    ]

    private static let fillerBeforeQuestionTerms: Set<String> = [
        "about", "at", "for", "from", "in", "know", "knew", "knows", "of", "on",
        "remember", "say", "see", "show", "tell", "think", "understand", "with", "wonder"
    ]

    private static let fillerBeforeSortTerms: Set<String> = [
        "feel", "feels", "is", "seem", "seems", "show", "shows", "was"
    ]

    private static let fillerBeforeAuxiliaryTerms: Set<String> = [
        "hard", "long", "many", "much", "often", "soon", "well"
    ]

    private static let fillerFollowingAuxiliaries: Set<String> = [
        "am", "are", "can", "could", "did", "do", "does", "had", "has",
        "have", "is", "may", "might", "should", "was", "were", "will", "would"
    ]

    private static let fillerDeterminers: Set<String> = [
        "any", "her", "his", "its", "my", "our", "some", "their", "your"
    ]

    private static let fillerModifierTerms: Set<String> = [
        "actual", "different", "main", "other", "real", "specific"
    ]

    private static let bareComplementVerbs: Set<String> = [
        "add", "capture", "collect", "get", "have", "include", "keep", "need",
        "provide", "show", "store", "use"
    ]

    private static let bareComplementNouns: Set<String> = [
        "access", "context", "data", "details", "history", "information",
        "metadata", "storage", "support", "tracking"
    ]

    private static let literalFillerMarkers: Set<String> = [
        "exact", "exactly", "literal", "literally", "phrase", "term", "token", "word"
    ]

    private static let literalRepetitionMarkers: Set<String> = [
        "exact", "exactly", "literal", "literally", "phrase", "term", "word"
    ]

    private static let literalFillerRequestVerbs: Set<String> = [
        "include", "insert", "keep", "output", "preserve", "print", "remove", "repeat",
        "replace", "return", "say", "spell", "type", "use", "write"
    ]

    private static let knownASRCorrections: [String: Set<String>] = [
        "agations": ["agents"],
        "subagations": ["subagents"]
    ]

    private static let literalFillerRequestBridges: Set<String> = [
        "exactly", "just", "only", "the"
    ]

    private static let lexicalLikePreviousTerms: Set<String> = [
        "example", "examples", "feel", "feels", "felt", "he", "i", "language",
        "languages", "look", "looked", "looks", "seem", "seemed", "seems", "she",
        "sound", "sounded", "sounds", "they", "thing", "things", "tool", "tools",
        "we", "would", "you"
    ]

    private static let lexicalLikeNextDeterminers: Set<String> = [
        "a", "an", "that", "the", "these", "this", "those"
    ]

    private static let sentenceInitialDiscourseFollowers: Set<String> = [
        "he", "i", "she", "they", "we"
    ]

    private static let lexicalNoPredecessors: Set<String> = [
        "are", "is", "mean", "means", "meant", "remain", "remains", "said", "say",
        "says", "was", "were"
    ]

    private static let safeOrthographicCompounds: Set<String> = [
        "data set|dataset",
        "dataset|data set"
    ]

    private static let stutterRepetitionTerms: Set<String> = [
        "a", "an", "and", "for", "in", "my", "of", "on", "or", "our",
        "the", "their", "to", "your"
    ]

    private static let likelyVerbAfterDiscourseLike: Set<String> = [
        "add", "analyze", "build", "change", "check", "continue", "create",
        "detect", "do", "figure", "find", "get", "have", "implement", "keep",
        "launch", "make", "prepare", "read", "run", "search", "see", "show",
        "tap", "tell", "think", "try", "use", "verify", "write"
    ]

    private static let comparisonLikePredecessors: Set<String> = [
        "be", "been", "being", "feel", "feels", "felt", "is", "look", "looked",
        "looks", "seem", "seemed", "seems", "smell", "smells", "sound",
        "sounded", "sounds", "taste", "tastes", "was", "were"
    ]

    private static let preferenceLikePredecessors: Set<String> = [
        "i", "you", "we", "they", "he", "she", "would", "could", "should",
        "might", "may", "do", "does", "did", "don't", "doesn't", "didn't"
    ]

    private static let discourseLikePredecessors: Set<String> = [
        "and", "but", "because", "between", "if", "maybe", "perhaps", "possibly",
        "probably", "so", "then", "therefore", "when", "where", "while"
    ]

    private static let exampleLikePredecessors: Set<String> = [
        "editor", "editors", "example", "examples", "language", "languages", "thing",
        "things", "tool", "tools"
    ]

    private static let numberWords: [String: Int64] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
        "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40,
        "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]

    private static let numberScales: [String: Int64] = [
        "hundred": 100,
        "thousand": 1_000,
        "million": 1_000_000,
        "billion": 1_000_000_000,
        "trillion": 1_000_000_000_000
    ]

    func validate(
        source: String,
        candidate: String,
        mode: SemanticEditingMode = .general,
        locale: Locale = Locale(identifier: "en"),
        scope: SemanticEditingScope = .wholeDocument,
        removeFillerWords: Bool = false,
        glossaryTerms: [String] = []
    ) throws {
        let result = try validateAndSanitize(
            source: source,
            candidate: candidate,
            mode: mode,
            locale: locale,
            scope: scope,
            removeFillerWords: removeFillerWords,
            glossaryTerms: glossaryTerms
        )
        if let reason = result.reasons.first {
            throw reason
        }
    }

    func validateAndSanitize(
        source: String,
        candidate: String,
        mode: SemanticEditingMode = .general,
        locale: Locale = Locale(identifier: "en"),
        scope: SemanticEditingScope = .wholeDocument,
        removeFillerWords: Bool = false,
        glossaryTerms: [String] = []
    ) throws -> TranscriptEditValidationResult {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { throw TranscriptEditValidationError.emptyOutput }
        guard source != candidate else {
            return TranscriptEditValidationResult(
                text: candidate,
                revertedChangeCount: 0,
                reasons: [],
                reasonCounts: []
            )
        }

        let policy = SemanticEditingPolicy.policy(
            for: mode,
            removeFillerWords: removeFillerWords
        )
        let glossary = sanitizedGlossary(glossaryTerms)
        try validateResourceBounds(source: source, candidate: candidate, policy: policy)

        let initial = try analyze(
            source: source,
            candidate: candidate,
            policy: policy,
            locale: locale,
            scope: scope,
            glossaryTerms: glossary
        )
        guard !initial.unsafeHunks.isEmpty else {
            if let failure = initial.globalProtectionFailure { throw failure }
            try validateOutputShape(source: source, candidate: candidate)
            return TranscriptEditValidationResult(
                text: candidate,
                revertedChangeCount: 0,
                reasons: [],
                reasonCounts: []
            )
        }

        let sanitized = restoreUnsafeHunks(
            source: source,
            candidate: candidate,
            unsafeHunks: initial.unsafeHunks,
            policy: policy,
            locale: locale
        )
        guard sanitized != candidate else {
            throw initial.unsafeHunks[0].1
        }

        try validateResourceBounds(source: source, candidate: sanitized, policy: policy)
        let final = try analyze(
            source: source,
            candidate: sanitized,
            policy: policy,
            locale: locale,
            scope: scope,
            glossaryTerms: glossary
        )
        guard final.unsafeHunks.isEmpty, final.globalProtectionFailure == nil else {
            throw final.unsafeHunks.first?.1
                ?? final.globalProtectionFailure
                ?? TranscriptEditValidationError.unsafeSubstitution
        }
        try validateOutputShape(source: source, candidate: sanitized)

        let reasonCounts = summarizedReasons(initial.unsafeHunks.map(\.1))
        return TranscriptEditValidationResult(
            text: sanitized,
            revertedChangeCount: initial.unsafeHunks.count,
            reasons: reasonCounts.map(\.reason),
            reasonCounts: reasonCounts
        )
    }

    private func analyze(
        source: String,
        candidate: String,
        policy: SemanticEditingPolicy,
        locale: Locale,
        scope: SemanticEditingScope,
        glossaryTerms: [String]
    ) throws -> Analysis {
        let sourceTokens = tokens(in: source)
        let candidateTokens = tokens(in: candidate)
        guard !sourceTokens.isEmpty else {
            if source == candidate {
                return Analysis(unsafeHunks: [], globalProtectionFailure: nil)
            }
            throw TranscriptEditValidationError.unsafeSubstitution
        }

        let correctionSpans = correctionSpans(
            in: source,
            candidate: candidate,
            mode: policy.mode,
            locale: locale
        )
        let ignoredCorrectionTokenIndices = Set(sourceTokens.indices.filter { index in
            correctionSpans.contains {
                NSIntersectionRange(sourceTokens[index].range, $0.supersededRange).length > 0
            }
        })
        let alignment = alignedMatches(
            source: sourceTokens,
            candidate: candidateTokens,
            ignoringSourceIndices: ignoredCorrectionTokenIndices
        )
        let hunks = editHunks(
            source: source,
            candidate: candidate,
            sourceTokens: sourceTokens,
            candidateTokens: candidateTokens,
            matches: alignment
        )
        var unsafe: [(EditHunk, TranscriptEditValidationError)] = []
        for hunk in hunks {
            let disposition = classifyEdit(
                for: hunk,
                source: source,
                candidate: candidate,
                sourceTokens: sourceTokens,
                candidateTokens: candidateTokens,
                policy: policy,
                locale: locale,
                correctionSpans: correctionSpans,
                glossaryTerms: glossaryTerms
            )
            if case .reject(let reason) = disposition {
                unsafe.append((hunk, reason))
            }
        }

        // Semantic acceptance is local and evidence-based. A document may
        // contain any number of independently proven-safe edits; raw edit
        // percentages do not establish whether meaning was preserved.
        if unsafe.isEmpty {
            try validateTerminalIntegrity(
                sourceTokens: sourceTokens,
                candidateTokens: candidateTokens,
                hunks: hunks,
                policy: policy
            )
        }

        let appliedCorrectionSpans = correctionSpans.filter { correction in
            hunks.contains { hunk in
                isVerifiedCorrectionHunk(
                    hunk,
                    sourceTokens: sourceTokens,
                    correctionSpans: [correction]
                )
            }
        }

        let globalFailure = globalProtectionFailure(
            source: source,
            candidate: candidate,
            policy: policy,
            glossaryTerms: glossaryTerms,
            correctionSpans: appliedCorrectionSpans
        )
        _ = locale
        _ = scope
        return Analysis(unsafeHunks: unsafe, globalProtectionFailure: globalFailure)
    }

    private func validateResourceBounds(
        source: String,
        candidate: String,
        policy: SemanticEditingPolicy
    ) throws {
        let sourceBytes = max(source.utf8.count, 1)
        let maximumBytes = max(
            Int(Double(sourceBytes) * policy.maximumRawExpansion),
            sourceBytes + 512
        )
        guard candidate.utf8.count <= maximumBytes else {
            throw TranscriptEditValidationError.excessiveExpansion
        }
    }

    private func validateOutputShape(
        source: String,
        candidate: String
    ) throws {
        guard !hasPathologicalPunctuation(source: source, candidate: candidate) else {
            throw TranscriptEditValidationError.excessiveNovelContent
        }
        guard !hasUnexpectedSymbols(source: source, candidate: candidate) else {
            throw TranscriptEditValidationError.excessiveNovelContent
        }

        let sourcePrefix = normalizedOutputPrefix(source)
        let candidatePrefix = normalizedOutputPrefix(candidate)
        let normalizedSource = source
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
        if looksLikeRefusal(candidatePrefix),
           !looksLikeRefusal(sourcePrefix),
           !containsRefusalPhrase(normalizedSource) {
            throw TranscriptEditValidationError.likelyRefusal
        }
        if hasUnexpectedOutputLabel(candidatePrefix),
           !hasUnexpectedOutputLabel(sourcePrefix),
           !containsOutputLabel(normalizedSource) {
            throw TranscriptEditValidationError.unexpectedOutputLabel
        }
        if looksLikePromptResponse(candidatePrefix),
           !looksLikePromptResponse(sourcePrefix),
           !containsPromptResponsePhrase(normalizedSource) {
            throw TranscriptEditValidationError.likelyPromptResponse
        }
    }

    private func classifyEdit(
        for hunk: EditHunk,
        source: String,
        candidate: String,
        sourceTokens: [Token],
        candidateTokens: [Token],
        policy: SemanticEditingPolicy,
        locale: Locale,
        correctionSpans: [CorrectionSpan],
        glossaryTerms: [String]
    ) -> EditDisposition {
        let sourceSlice = Array(sourceTokens[hunk.sourceTokenRange])
        let candidateSlice = Array(candidateTokens[hunk.candidateTokenRange])
        let sourceSegment = (source as NSString).substring(with: hunk.sourceCharacterRange)
        let candidateSegment = (candidate as NSString).substring(with: hunk.candidateCharacterRange)

        if isVerifiedCorrectionHunk(
            hunk,
            sourceTokens: sourceTokens,
            correctionSpans: correctionSpans
        ) {
            return .accept(.explicitCorrection)
        }

        if let changed = changedSemanticAnchor(
            sourceTokens: sourceSlice,
            candidateTokens: candidateSlice,
            protectsPerspective: policy.protectsPerspective
        ) {
            return .reject(.protectedTermChanged(changed))
        }

        let verifiedASRCorrection = likelyASRCorrection(
            sourceTokens: sourceSlice,
            candidateTokens: candidateSlice,
            sourceSegment: sourceSegment,
            candidateSegment: candidateSegment,
            glossaryTerms: glossaryTerms
        )

        if let changed = changedProtectedLiteral(
            source: source,
            candidate: candidate,
            sourceRange: hunk.sourceCharacterRange,
            candidateRange: hunk.candidateCharacterRange,
            policy: policy,
            allowIntroducedIdentifier: verifiedASRCorrection
        ) {
            return .reject(.protectedLiteralChanged(changed))
        }

        if sourceGlossaryTermWasChanged(
            sourceSegment: sourceSegment,
            candidateSegment: candidateSegment,
            glossaryTerms: glossaryTerms
        ) {
            return .reject(.protectedTermChanged("glossary"))
        }

        if sourceSlice.isEmpty {
            return .reject(.excessiveNovelContent)
        }
        if candidateSlice.isEmpty {
            if isAdjacentRepetition(
                hunk: hunk,
                sourceTokens: sourceTokens
            ), policy.mode != .creativeProse,
               !hasClausePunctuation(sourceSegment),
               !isLiteralEditContext(hunk: hunk, allSourceTokens: sourceTokens) {
                return .accept(.repetitionCleanup)
            }
            let removableIndices = removableCleanupTokenIndices(
                in: hunk,
                source: source,
                policy: policy,
                locale: locale,
                sourceTokens: sourceTokens
            )
            if removableIndices.count == hunk.sourceTokenRange.count {
                return .accept(.fillerCleanup)
            }
            return .reject(.unverifiedDeletion)
        }

        if isSafeOrthographicBoundaryChange(
            sourceTokens: sourceSlice,
            candidateTokens: candidateSlice
        ) {
            return .accept(.orthographicNormalization)
        }
        if numberTextEquivalent(sourceSegment, candidateSegment) {
            return policy.mode == .creativeProse
                ? .reject(.protectedLiteralChanged("number"))
                : .accept(.numberFormatting)
        }
        if isSafeBoundedNormalization(
            sourceTokens: sourceSlice,
            candidateTokens: candidateSlice,
            mode: policy.mode
        ) {
            return .accept(.boundedNormalization)
        }
        if verifiedASRCorrection {
            return .accept(.asrCorrection)
        }

        if isNearRepetitionReplacement(
            sourceTokens: sourceSlice,
            candidateTokens: candidateSlice
        ), policy.mode != .creativeProse,
           !hasClausePunctuation(sourceSegment),
           !isLiteralEditContext(hunk: hunk, allSourceTokens: sourceTokens) {
            return .accept(.repetitionCleanup)
        }
        return .reject(.unsafeSubstitution)
    }

    private func isSafeBoundedNormalization(
        sourceTokens: [Token],
        candidateTokens: [Token],
        mode: SemanticEditingMode
    ) -> Bool {
        guard mode != .creativeProse else { return false }
        let source = sourceTokens.map(\.normalized).joined(separator: " ")
        let candidate = candidateTokens.map(\.normalized).joined(separator: " ")
        let universal: Set<String> = [
            "gonna|going to",
            "wanna|want to",
            "data set|dataset",
            "dataset|data set"
        ]
        if universal.contains("\(source)|\(candidate)") { return true }
        guard mode == .general else { return false }
        let general: Set<String> = [
            "like|which",
            "like have|which have",
            "like has|which has",
            "do an action|perform an action",
            "do an action|trigger an action"
        ]
        return general.contains("\(source)|\(candidate)")
    }

    private func removableCleanupTokenIndices(
        in hunk: EditHunk,
        source: String,
        policy: SemanticEditingPolicy,
        locale: Locale,
        sourceTokens: [Token]
    ) -> [Int] {
        guard hunk.candidateTokenRange.isEmpty else { return [] }
        let sourceSegment = (source as NSString).substring(with: hunk.sourceCharacterRange)
        let completeSlice = Array(sourceTokens[hunk.sourceTokenRange])
        if isContextualFillerDeletion(
            sourceTokens: completeSlice,
            sourceSegment: sourceSegment,
            policy: policy,
            locale: locale,
            hunk: hunk,
            allSourceTokens: sourceTokens
        ) {
            return Array(hunk.sourceTokenRange)
        }

        return hunk.sourceTokenRange.filter { index in
            let token = sourceTokens[index]
            let repeatsPrevious = index > 0
                && sourceTokens[index - 1].normalized == token.normalized
            let repeatsNext = index + 1 < sourceTokens.count
                && sourceTokens[index + 1].normalized == token.normalized
            if Self.stutterRepetitionTerms.contains(token.normalized),
               token.surface == token.surface.lowercased(),
               repeatsPrevious || repeatsNext {
                return true
            }
            return isContextualFillerDeletion(
                sourceTokens: [sourceTokens[index]],
                sourceSegment: sourceSegment,
                policy: policy,
                locale: locale,
                hunk: hunk,
                allSourceTokens: sourceTokens
            )
        }
    }

    private func alignedMatches(
        source: [Token],
        candidate: [Token],
        ignoringSourceIndices: Set<Int> = []
    ) -> [Match] {
        let retainedSourceIndices = source.indices.filter { !ignoringSourceIndices.contains($0) }
        let sourceCount = retainedSourceIndices.count
        let candidateCount = candidate.count
        guard sourceCount > 0, candidateCount > 0 else { return [] }

        // A weighted LCS avoids aligning repeated filler/function words at the
        // expense of nearby content. The former CollectionDifference-based
        // alignment could turn "in in like proportion in comparison" into a
        // deletion of content simply by matching the wrong "in".
        var scores = Array(
            repeating: Array(repeating: 0, count: candidateCount + 1),
            count: sourceCount + 1
        )
        for sourceOffset in stride(from: sourceCount - 1, through: 0, by: -1) {
            for candidateOffset in stride(from: candidateCount - 1, through: 0, by: -1) {
                let originalSourceIndex = retainedSourceIndices[sourceOffset]
                let sourceToken = source[originalSourceIndex]
                let candidateToken = candidate[candidateOffset]
                let skipSource = scores[sourceOffset + 1][candidateOffset]
                let skipCandidate = scores[sourceOffset][candidateOffset + 1]
                var best = max(skipSource, skipCandidate)
                if sourceToken.normalized == candidateToken.normalized {
                    let displacement = min(abs(originalSourceIndex - candidateOffset), 20)
                    let match = alignmentWeight(for: sourceToken.normalized) * 100
                        - displacement
                        + scores[sourceOffset + 1][candidateOffset + 1]
                    best = max(best, match)
                }
                scores[sourceOffset][candidateOffset] = best
            }
        }

        var matches: [Match] = []
        var sourceOffset = 0
        var candidateOffset = 0
        while sourceOffset < sourceCount, candidateOffset < candidateCount {
            let originalSourceIndex = retainedSourceIndices[sourceOffset]
            let sourceToken = source[originalSourceIndex]
            let candidateToken = candidate[candidateOffset]
            if sourceToken.normalized == candidateToken.normalized {
                let displacement = min(abs(originalSourceIndex - candidateOffset), 20)
                let match = alignmentWeight(for: sourceToken.normalized) * 100
                    - displacement
                    + scores[sourceOffset + 1][candidateOffset + 1]
                if scores[sourceOffset][candidateOffset] == match {
                    matches.append(Match(
                        source: originalSourceIndex,
                        candidate: candidateOffset
                    ))
                    sourceOffset += 1
                    candidateOffset += 1
                    continue
                }
            }

            let skipSource = scores[sourceOffset + 1][candidateOffset]
            let skipCandidate = scores[sourceOffset][candidateOffset + 1]
            if skipSource > skipCandidate {
                sourceOffset += 1
            } else if skipCandidate > skipSource {
                candidateOffset += 1
            } else if isLowValueAlignmentToken(sourceToken.normalized) {
                sourceOffset += 1
            } else {
                candidateOffset += 1
            }
        }
        return matches
    }

    private func alignmentWeight(for token: String) -> Int {
        if Self.semanticAnchorTerms.contains(token)
            || Self.uncertaintyAnchorTerms.contains(token) {
            return 10
        }
        if Self.fillerTerms.contains(token) || token == "like" || token == "basically" {
            return 1
        }
        if Self.stutterRepetitionTerms.contains(token) { return 2 }
        return 5
    }

    private func isLowValueAlignmentToken(_ token: String) -> Bool {
        alignmentWeight(for: token) <= 2
    }

    private func editHunks(
        source: String,
        candidate: String,
        sourceTokens: [Token],
        candidateTokens: [Token],
        matches: [Match]
    ) -> [EditHunk] {
        var hunks: [EditHunk] = []
        var sourceStart = 0
        var candidateStart = 0
        var previousSourceMatch: Int?
        var previousCandidateMatch: Int?

        for match in matches + [Match(source: sourceTokens.count, candidate: candidateTokens.count)] {
            if sourceStart < match.source || candidateStart < match.candidate {
                let sourceCharacterRange = characterRange(
                    in: source,
                    tokens: sourceTokens,
                    previousMatch: previousSourceMatch,
                    nextMatch: match.source < sourceTokens.count ? match.source : nil
                )
                let candidateCharacterRange = characterRange(
                    in: candidate,
                    tokens: candidateTokens,
                    previousMatch: previousCandidateMatch,
                    nextMatch: match.candidate < candidateTokens.count ? match.candidate : nil
                )
                hunks.append(EditHunk(
                    sourceTokenRange: sourceStart..<match.source,
                    candidateTokenRange: candidateStart..<match.candidate,
                    sourceCharacterRange: sourceCharacterRange,
                    candidateCharacterRange: candidateCharacterRange
                ))
            }
            guard match.source < sourceTokens.count, match.candidate < candidateTokens.count else {
                break
            }
            previousSourceMatch = match.source
            previousCandidateMatch = match.candidate
            sourceStart = match.source + 1
            candidateStart = match.candidate + 1
        }
        return hunks
    }

    private func characterRange(
        in text: String,
        tokens: [Token],
        previousMatch: Int?,
        nextMatch: Int?
    ) -> NSRange {
        let nsText = text as NSString
        let lower = previousMatch.map { NSMaxRange(tokens[$0].range) } ?? 0
        let upper = nextMatch.map { tokens[$0].range.location } ?? nsText.length
        return NSRange(location: lower, length: max(0, upper - lower))
    }

    private func restoreUnsafeHunks(
        source: String,
        candidate: String,
        unsafeHunks: [(EditHunk, TranscriptEditValidationError)],
        policy: SemanticEditingPolicy,
        locale: Locale
    ) -> String {
        let mutable = NSMutableString(string: candidate)
        let nsSource = source as NSString
        let sourceTokens = tokens(in: source)
        for (hunk, _) in unsafeHunks.sorted(by: {
            $0.0.candidateCharacterRange.location > $1.0.candidateCharacterRange.location
        }) {
            let replacement: String
            if hunk.candidateTokenRange.isEmpty {
                let removable = Set(removableCleanupTokenIndices(
                    in: hunk,
                    source: source,
                    policy: policy,
                    locale: locale,
                    sourceTokens: sourceTokens
                ))
                if !removable.isEmpty,
                   removable.count < hunk.sourceTokenRange.count {
                    replacement = sourceSegment(
                        source,
                        for: hunk,
                        removingTokenIndices: removable,
                        sourceTokens: sourceTokens
                    )
                } else {
                    replacement = nsSource.substring(with: hunk.sourceCharacterRange)
                }
            } else {
                replacement = nsSource.substring(with: hunk.sourceCharacterRange)
            }
            mutable.replaceCharacters(
                in: hunk.candidateCharacterRange,
                with: replacement
            )
        }
        return mutable as String
    }

    private func sourceSegment(
        _ source: String,
        for hunk: EditHunk,
        removingTokenIndices indices: Set<Int>,
        sourceTokens: [Token]
    ) -> String {
        let nsSource = source as NSString
        let original = nsSource.substring(with: hunk.sourceCharacterRange)
        let mutable = NSMutableString(string: original)
        for index in indices.sorted(by: >) {
            let tokenRange = sourceTokens[index].range
            let relative = NSRange(
                location: tokenRange.location - hunk.sourceCharacterRange.location,
                length: tokenRange.length
            )
            guard relative.location >= 0,
                  NSMaxRange(relative) <= mutable.length else { continue }
            mutable.replaceCharacters(in: relative, with: "")
        }

        let hadLeadingWhitespace = original.first?.isWhitespace == true
        let hadTrailingWhitespace = original.last?.isWhitespace == true
        var repaired = mutable as String
        repaired = repaired.replacingOccurrences(
            of: #"[ \t]+([,.;:!?])"#,
            with: "$1",
            options: .regularExpression
        )
        repaired = repaired.replacingOccurrences(
            of: #"(^|[\s,;:])[,;:]+(?=\s|$)"#,
            with: "$1",
            options: .regularExpression
        )
        repaired = repaired.replacingOccurrences(
            of: #"[ \t]{2,}"#,
            with: " ",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespaces)
        if repaired.isEmpty { return hadLeadingWhitespace || hadTrailingWhitespace ? " " : "" }
        if hadLeadingWhitespace { repaired = " " + repaired }
        if hadTrailingWhitespace { repaired += " " }
        return repaired
    }

    private func changedSemanticAnchor(
        sourceTokens: [Token],
        candidateTokens: [Token],
        protectsPerspective: Bool
    ) -> String? {
        var protected = Self.semanticAnchorTerms
        protected.formUnion(Self.uncertaintyAnchorTerms)
        if protectsPerspective { protected.formUnion(Self.perspectiveTerms) }
        let source = sourceTokens.map(\.normalized).filter(protected.contains)
        let candidate = candidateTokens.map(\.normalized).filter(protected.contains)
        guard source != candidate else { return nil }
        return source.first ?? candidate.first ?? "semantic-anchor"
    }

    private func changedProtectedLiteral(
        source: String,
        candidate: String,
        sourceRange: NSRange,
        candidateRange: NSRange,
        policy: SemanticEditingPolicy,
        allowIntroducedIdentifier: Bool
    ) -> String? {
        if policy.mode == .general {
            let allSource = hardProtectedSpans(in: source, policy: policy)
                .filter { $0.kind != .identifier }
            let allCandidate = hardProtectedSpans(in: candidate, policy: policy)
                .filter { $0.kind != .identifier }
            if protectedSpanSequencesEquivalent(
                allSource,
                allCandidate,
                allowCrossKindReordering: true
            ) {
                return nil
            }
        }
        let sourceSpans = hardProtectedSpans(in: source, policy: policy).filter {
            NSIntersectionRange($0.range, sourceRange).length > 0
        }
        var candidateSpans = hardProtectedSpans(in: candidate, policy: policy).filter {
            NSIntersectionRange($0.range, candidateRange).length > 0
        }
        if allowIntroducedIdentifier,
           !sourceSpans.contains(where: { $0.kind == .identifier }) {
            candidateSpans.removeAll(where: { $0.kind == .identifier })
        }
        guard protectedSpanSequencesEquivalent(
            sourceSpans,
            candidateSpans,
            allowCrossKindReordering: policy.mode == .general
        ) else {
            return sourceSpans.first?.kind.rawValue
                ?? candidateSpans.first?.kind.rawValue
                ?? "literal"
        }
        return nil
    }

    private func globalProtectionFailure(
        source: String,
        candidate: String,
        policy: SemanticEditingPolicy,
        glossaryTerms: [String],
        correctionSpans: [CorrectionSpan]
    ) -> TranscriptEditValidationError? {
        if let anchor = changedSemanticAnchorPunctuation(source: source, candidate: candidate) {
            return .protectedTermChanged(anchor)
        }
        if let kind = changedProtectedTokenCasing(
            source: source,
            candidate: candidate,
            glossaryTerms: glossaryTerms
        ) {
            return .protectedLiteralChanged(kind)
        }
        let sourceSpans = hardProtectedSpans(in: source, policy: policy).filter { span in
            !correctionSpans.contains {
                NSIntersectionRange(span.range, $0.supersededRange).length > 0
            }
        }
        let candidateSpans = hardProtectedSpans(in: candidate, policy: policy)
        let sourceIdentifiers = sourceSpans.filter { $0.kind == .identifier }
        let candidateIdentifiers = candidateSpans.filter { $0.kind == .identifier }
        if !sourceIdentifiers.isEmpty,
           !isProtectedSubsequence(sourceIdentifiers, of: candidateIdentifiers) {
            return .protectedLiteralChanged("identifier")
        }
        if !protectedSpanSequencesEquivalent(
            sourceSpans.filter { $0.kind != .identifier },
            candidateSpans.filter { $0.kind != .identifier },
            allowCrossKindReordering: policy.mode == .general
        ) {
            let kind = sourceSpans.first?.kind.rawValue
                ?? candidateSpans.first?.kind.rawValue
                ?? "literal"
            return .protectedLiteralChanged(kind)
        }
        for term in glossaryTerms where countExactOccurrences(of: term, in: source) > 0 {
            guard countExactOccurrences(of: term, in: source)
                    == countExactOccurrences(of: term, in: candidate) else {
                return .protectedTermChanged("glossary")
            }
        }
        return nil
    }

    private func hardProtectedSpans(
        in text: String,
        policy: SemanticEditingPolicy
    ) -> [ProtectedTranscriptSpan] {
        let spans = ProtectedTranscriptSpanDetector.spans(in: text).filter { span in
            span.kind != .quotation || policy.protectsQuotedTextExactly
        }
        // Prefer a single outer span of the same kind when regular expressions
        // overlap (for example, the digit inside "50 billion"). Different
        // kinds intentionally remain independently protected.
        var result: [ProtectedTranscriptSpan] = []
        for span in spans {
            if result.contains(where: {
                $0.kind == span.kind
                    && NSLocationInRange(span.range.location, $0.range)
                    && NSMaxRange(span.range) <= NSMaxRange($0.range)
            }) {
                continue
            }
            result.append(span)
        }
        return result
    }

    private func protectedSpanSequencesEquivalent(
        _ source: [ProtectedTranscriptSpan],
        _ candidate: [ProtectedTranscriptSpan],
        allowCrossKindReordering: Bool
    ) -> Bool {
        guard source.count == candidate.count else { return false }
        if allowCrossKindReordering {
            let kinds = Set(source.map(\.kind)).union(candidate.map(\.kind))
            return kinds.allSatisfy { kind in
                protectedSpanSequencesEquivalent(
                    source.filter { $0.kind == kind },
                    candidate.filter { $0.kind == kind },
                    allowCrossKindReordering: false
                )
            }
        }
        return zip(source, candidate).allSatisfy { lhs, rhs in
            guard lhs.kind == rhs.kind else { return false }
            switch lhs.kind {
            case .number:
                return numberTextEquivalent(lhs.literal, rhs.literal)
            case .negativeContraction:
                return normalizedContraction(lhs.literal) == normalizedContraction(rhs.literal)
            default:
                return lhs.literal.precomposedStringWithCanonicalMapping
                    == rhs.literal.precomposedStringWithCanonicalMapping
            }
        }
    }

    private func isProtectedSubsequence(
        _ source: [ProtectedTranscriptSpan],
        of candidate: [ProtectedTranscriptSpan]
    ) -> Bool {
        var candidateIndex = candidate.startIndex
        for sourceSpan in source {
            while candidateIndex < candidate.endIndex,
                  !protectedSpanSequencesEquivalent(
                    [sourceSpan],
                    [candidate[candidateIndex]],
                    allowCrossKindReordering: false
                  ) {
                candidateIndex = candidate.index(after: candidateIndex)
            }
            guard candidateIndex < candidate.endIndex else { return false }
            candidateIndex = candidate.index(after: candidateIndex)
        }
        return true
    }

    private func validateTerminalIntegrity(
        sourceTokens: [Token],
        candidateTokens: [Token],
        hunks: [EditHunk],
        policy: SemanticEditingPolicy
    ) throws {
        guard let suffix = hunks.last,
              suffix.sourceTokenRange.upperBound == sourceTokens.count,
              suffix.candidateTokenRange.upperBound == candidateTokens.count else { return }
        let sourceSuffix = Array(sourceTokens[suffix.sourceTokenRange])
        let candidateSuffix = Array(candidateTokens[suffix.candidateTokenRange])
        let meaningfulSource = sourceSuffix.filter {
            !Self.fillerTerms.contains($0.normalized)
        }
        if candidateSuffix.isEmpty,
           meaningfulSource.count >= 2,
           !isAdjacentRepetition(hunk: suffix, sourceTokens: sourceTokens) {
            throw TranscriptEditValidationError.likelyTruncated
        }
        _ = policy
    }

    private func correctionSpans(
        in source: String,
        candidate: String,
        mode: SemanticEditingMode,
        locale: Locale
    ) -> [CorrectionSpan] {
        guard isEnglishLanguage(locale) else { return [] }
        let expression = mode == .general
            ? Self.generalCorrectionCuePattern
            : Self.strictCorrectionCuePattern
        let nsSource = source as NSString
        let fullRange = NSRange(location: 0, length: nsSource.length)
        let protectedRanges = ProtectedTranscriptSpanDetector.ranges(in: source)
        return expression.matches(in: source, range: fullRange).compactMap { cue in
            guard !protectedRanges.contains(where: {
                NSIntersectionRange($0, cue.range).length > 0
            }) else { return nil }
            let replacementStart = NSMaxRange(cue.range)
            let replacementEnd = nextSentenceBoundary(after: replacementStart, in: nsSource)
            guard replacementStart < replacementEnd else { return nil }
            let replacementRange = NSRange(
                location: replacementStart,
                length: replacementEnd - replacementStart
            )
            let replacement = nsSource.substring(with: replacementRange)
            let replacementTokenCount = max(tokens(in: replacement).count, 1)
            let inlineCue = isInlineCorrectionCue(cue.range, in: nsSource)
            guard !inlineCue || hasInlineCorrectionDelimiter(
                before: cue.range.location,
                in: nsSource
            ) else { return nil }
            let supersededStart: Int
            if inlineCue {
                guard let inlineStart = inlineCorrectionStart(
                    before: cue.range.location,
                    replacementTokenCount: replacementTokenCount,
                    source: source
                ) else { return nil }
                supersededStart = inlineStart
            } else {
                supersededStart = previousSentenceBoundary(
                    before: cue.range.location,
                    in: nsSource
                )
            }
            guard supersededStart < cue.range.location else { return nil }
            let supersededText = nsSource.substring(
                with: NSRange(
                    location: supersededStart,
                    length: cue.range.location - supersededStart
                )
            )
            let cueText = nsSource.substring(with: cue.range).lowercased()
            if cueText.hasPrefix("no"),
               let previous = tokens(in: source).last(where: {
                   NSMaxRange($0.range) <= cue.range.location
               }),
               Self.lexicalNoPredecessors.contains(previous.normalized) {
                return nil
            }
            let overlap = lexicalOverlap(
                lhs: tokens(in: supersededText).map(\.normalized),
                rhs: tokens(in: replacement).map(\.normalized)
            )
            if cueText.hasPrefix("actually")
                || cueText.hasPrefix("sorry")
                || cueText.hasPrefix("rather") {
                guard overlap >= 0.35 else { return nil }
            }
            if !inlineCue,
               (cueText.hasPrefix("no")
                || cueText.hasPrefix("wait")
                || cueText.hasPrefix("i mean")) {
                guard overlap >= 0.35 else { return nil }
            }
            guard orderedCoverage(
                sourceTokens: tokens(in: supersededText).map(\.normalized),
                candidateTokens: tokens(in: candidate).map(\.normalized)
            ) < 0.95 else { return nil }
            guard orderedCoverage(
                sourceTokens: tokens(in: replacement).map(\.normalized),
                candidateTokens: tokens(in: candidate).map(\.normalized)
            ) >= 0.70 else { return nil }
            return CorrectionSpan(
                supersededRange: NSRange(
                    location: supersededStart,
                    length: NSMaxRange(cue.range) - supersededStart
                ),
                replacementRange: replacementRange
            )
        }
    }

    private func lexicalOverlap(lhs: [String], rhs: [String]) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let left = Set(lhs.filter { !Self.semanticAnchorTerms.contains($0) })
        let right = Set(rhs.filter { !Self.semanticAnchorTerms.contains($0) })
        guard !left.isEmpty else { return 0 }
        return Double(left.intersection(right).count) / Double(left.count)
    }

    private func isVerifiedCorrectionHunk(
        _ hunk: EditHunk,
        sourceTokens: [Token],
        correctionSpans: [CorrectionSpan]
    ) -> Bool {
        guard !hunk.sourceTokenRange.isEmpty,
              hunk.candidateTokenRange.isEmpty else { return false }
        return correctionSpans.contains { correction in
            hunk.sourceTokenRange.allSatisfy { index in
                NSIntersectionRange(
                    sourceTokens[index].range,
                    correction.supersededRange
                ).length > 0
            }
        }
    }

    private func isInlineCorrectionCue(_ cueRange: NSRange, in text: NSString) -> Bool {
        guard cueRange.location > 0 else { return true }
        var cursor = cueRange.location - 1
        while cursor >= 0,
              let scalar = UnicodeScalar(text.character(at: cursor)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            cursor -= 1
        }
        guard cursor >= 0 else { return true }
        return !".!?".utf16.contains(text.character(at: cursor))
    }

    private func hasInlineCorrectionDelimiter(before location: Int, in text: NSString) -> Bool {
        guard location > 0 else { return false }
        var cursor = location - 1
        while cursor >= 0,
              let scalar = UnicodeScalar(text.character(at: cursor)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            cursor -= 1
        }
        guard cursor >= 0 else { return false }
        return ",;:—-".utf16.contains(text.character(at: cursor))
    }

    private func inlineCorrectionStart(
        before cueLocation: Int,
        replacementTokenCount: Int,
        source: String
    ) -> Int? {
        let preceding = tokens(in: source).filter { NSMaxRange($0.range) <= cueLocation }
        guard !preceding.isEmpty else { return nil }
        let index = max(0, preceding.count - replacementTokenCount)
        return preceding[index].range.location
    }

    private func previousSentenceBoundary(before location: Int, in text: NSString) -> Int {
        guard location > 0 else { return 0 }
        var cursor = location - 1
        while cursor >= 0,
              let scalar = UnicodeScalar(text.character(at: cursor)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            cursor -= 1
        }
        if cursor >= 0, ".!?".utf16.contains(text.character(at: cursor)) {
            cursor -= 1
        }
        while cursor >= 0 {
            if ".!?\n\r".utf16.contains(text.character(at: cursor)) {
                return cursor + 1
            }
            cursor -= 1
        }
        return 0
    }

    private func nextSentenceBoundary(after location: Int, in text: NSString) -> Int {
        var cursor = location
        while cursor < text.length {
            if ".!?\n\r".utf16.contains(text.character(at: cursor)) {
                return cursor + 1
            }
            cursor += 1
        }
        return text.length
    }

    private func isAdjacentRepetition(hunk: EditHunk, sourceTokens: [Token]) -> Bool {
        let removed = Array(sourceTokens[hunk.sourceTokenRange])
        guard !removed.isEmpty else { return false }
        if removed.count == 2,
           hunk.sourceTokenRange.lowerBound > 0,
           hunk.sourceTokenRange.upperBound < sourceTokens.count {
            let previous = sourceTokens[hunk.sourceTokenRange.lowerBound - 1].normalized
            let next = sourceTokens[hunk.sourceTokenRange.upperBound].normalized
            if previous == removed[1].normalized,
               singularPluralEquivalent(next, removed[0].normalized) {
                return true
            }
        }
        guard removed.allSatisfy({
            Self.stutterRepetitionTerms.contains($0.normalized)
                && $0.surface == $0.surface.lowercased()
        }) else { return false }
        let beforeStart = max(0, hunk.sourceTokenRange.lowerBound - removed.count)
        let before = Array(sourceTokens[beforeStart..<hunk.sourceTokenRange.lowerBound])
        let afterEnd = min(sourceTokens.count, hunk.sourceTokenRange.upperBound + removed.count)
        let after = Array(sourceTokens[hunk.sourceTokenRange.upperBound..<afterEnd])
        return nearEquivalentTokenSequence(removed, before)
            || nearEquivalentTokenSequence(removed, after)
    }

    private func singularPluralEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || lhs == rhs + "s" || rhs == lhs + "s"
    }

    private func isNearRepetitionReplacement(
        sourceTokens: [Token],
        candidateTokens: [Token]
    ) -> Bool {
        guard sourceTokens.count == candidateTokens.count * 2,
              candidateTokens.count > 0 else { return false }
        let candidate = candidateTokens.map(\.normalized)
        let prefix = sourceTokens.prefix(candidateTokens.count).map(\.normalized)
        let suffix = sourceTokens.suffix(candidateTokens.count).map(\.normalized)
        return (candidate == prefix && morphologicallyEquivalent(candidate, suffix))
            || (candidate == suffix && morphologicallyEquivalent(candidate, prefix))
    }

    private func morphologicallyEquivalent(_ lhs: [String], _ rhs: [String]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(singularPluralEquivalent)
    }

    private func nearEquivalentTokenSequence(_ lhs: [Token], _ rhs: [Token]) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        let left = normalizedJoin(lhs)
        let right = normalizedJoin(rhs)
        if left == right { return true }
        return lhs.count == rhs.count
            && lhs.count >= 2
            && orthographicDistance(left, right) <= 1
    }

    private func hasClausePunctuation(_ value: String) -> Bool {
        value.contains(",") || value.contains(";") || value.contains(":")
    }

    private func likelyASRCorrection(
        sourceTokens: [Token],
        candidateTokens: [Token],
        sourceSegment: String,
        candidateSegment: String,
        glossaryTerms: [String]
    ) -> Bool {
        let source = normalizedJoin(sourceTokens)
        let candidate = normalizedJoin(candidateTokens)
        guard !source.isEmpty, !candidate.isEmpty else { return false }
        guard !isDiacriticOnlyChange(sourceSegment, candidateSegment) else { return false }

        for term in glossaryTerms {
            let normalizedTerm = normalizeForComparison(term)
            if isGlossaryBackedReplacement(
                source: source,
                candidate: candidate,
                term: normalizedTerm
            ) {
                return true
            }
        }

        return Self.knownASRCorrections[source]?.contains(candidate) == true
    }

    private func isSafeOrthographicBoundaryChange(
        sourceTokens: [Token],
        candidateTokens: [Token]
    ) -> Bool {
        let source = sourceTokens.map(\.normalized).joined(separator: " ")
        let candidate = candidateTokens.map(\.normalized).joined(separator: " ")
        return Self.safeOrthographicCompounds.contains("\(source)|\(candidate)")
    }

    private func isGlossaryBackedReplacement(
        source: String,
        candidate: String,
        term: String
    ) -> Bool {
        let sourceCharacters = Array(source)
        let candidateCharacters = Array(candidate)
        let termCharacters = Array(term)
        guard !termCharacters.isEmpty,
              sourceCharacters.count >= candidateCharacters.count - termCharacters.count else {
            return false
        }
        let sourceReplacementLength = sourceCharacters.count
            - (candidateCharacters.count - termCharacters.count)
        guard sourceReplacementLength > 0,
              sourceReplacementLength <= sourceCharacters.count,
              termCharacters.count <= candidateCharacters.count else { return false }

        for candidateStart in 0...(candidateCharacters.count - termCharacters.count) {
            let candidateEnd = candidateStart + termCharacters.count
            guard Array(candidateCharacters[candidateStart..<candidateEnd]) == termCharacters else {
                continue
            }
            let candidateRemainder = Array(candidateCharacters[..<candidateStart])
                + Array(candidateCharacters[candidateEnd...])
            for sourceStart in 0...(sourceCharacters.count - sourceReplacementLength) {
                let sourceEnd = sourceStart + sourceReplacementLength
                let sourceRemainder = Array(sourceCharacters[..<sourceStart])
                    + Array(sourceCharacters[sourceEnd...])
                guard sourceRemainder == candidateRemainder else { continue }
                let sourceReplacement = String(sourceCharacters[sourceStart..<sourceEnd])
                let distance = orthographicDistance(sourceReplacement, term)
                if Double(distance)
                    / Double(max(max(sourceReplacement.count, term.count), 1)) <= 0.40 {
                    return true
                }
            }
        }
        return false
    }

    private func isContextualFillerDeletion(
        sourceTokens: [Token],
        sourceSegment: String,
        policy: SemanticEditingPolicy,
        locale: Locale,
        hunk: EditHunk,
        allSourceTokens: [Token]
    ) -> Bool {
        guard policy.removeFillerWords,
              policy.mode != .creativeProse,
              isEnglishLanguage(locale),
              !sourceTokens.isEmpty else { return false }
        guard !sourceTokens.contains(where: isAllCapsAcronym) else { return false }
        guard !sourceTokens.contains(where: {
            isTitlecaseFillerOutsideSentenceStart(
                $0,
                sourceSegment: sourceSegment,
                hunk: hunk
            )
        }) else { return false }
        guard !sourceTokens.contains(where: {
            isLikelyMeasurementUnit(
                $0,
                allSourceTokens: allSourceTokens,
                sourceSegment: sourceSegment,
                hunk: hunk
            )
        }) else { return false }
        let contextStart = max(0, hunk.sourceTokenRange.lowerBound - 4)
        let contextEnd = min(allSourceTokens.count, hunk.sourceTokenRange.upperBound + 3)
        let precedingRequestTokens = allSourceTokens[
            max(0, hunk.sourceTokenRange.lowerBound - 4)..<hunk.sourceTokenRange.lowerBound
        ].map(\.normalized)
        let hasLiteralRequestPrefix = precedingRequestTokens.indices.contains { index in
            Self.literalFillerRequestVerbs.contains(precedingRequestTokens[index])
                && precedingRequestTokens[precedingRequestTokens.index(after: index)...]
                    .allSatisfy(Self.literalFillerRequestBridges.contains)
        }
        if allSourceTokens[contextStart..<contextEnd].contains(where: {
            Self.literalFillerMarkers.contains($0.normalized)
        }) || hasLiteralRequestPrefix {
            return false
        }
        if sourceTokens.allSatisfy({ Self.fillerTerms.contains($0.normalized) }) {
            return true
        }

        if policy.mode == .general,
           sourceTokens.map(\.normalized) == ["for", "example"],
           sourceSegment.contains(where: { ".!?".contains($0) }) {
            return true
        }

        // Every removed token must independently be recognizable as verbal
        // scaffolding. This deliberately admits "basically" (which the old
        // implementation listed but could never actually accept).
        guard sourceTokens.allSatisfy({ token in
            Self.fillerTerms.contains(token.normalized)
                || token.normalized == "like"
                || token.normalized == "basically"
        }) else { return false }

        for token in sourceTokens {
            if Self.fillerTerms.contains(token.normalized) {
                continue
            }
            if token.normalized == "basically" {
                guard isRemovableDiscourseBasically(
                    token,
                    sourceSegment: sourceSegment,
                    hunk: hunk,
                    allSourceTokens: allSourceTokens
                ) else { return false }
                continue
            }
            guard isRemovableDiscourseLike(
                token,
                policy: policy,
                sourceSegment: sourceSegment,
                hunk: hunk,
                allSourceTokens: allSourceTokens
            ) else { return false }
        }
        return true
    }

    private func isLikelyMeasurementUnit(
        _ token: Token,
        allSourceTokens: [Token],
        sourceSegment: String,
        hunk: EditHunk
    ) -> Bool {
        guard token.normalized == "um",
              let index = allSourceTokens.firstIndex(where: { $0.range == token.range }),
              index > 0 else { return false }
        let previous = allSourceTokens[index - 1]
        guard previous.surface.allSatisfy(\.isNumber) else { return false }
        let gap = NSRange(
            location: NSMaxRange(previous.range) - hunk.sourceCharacterRange.location,
            length: max(0, token.range.location - NSMaxRange(previous.range))
        )
        let segment = sourceSegment as NSString
        guard gap.location >= 0, NSMaxRange(gap) <= segment.length else { return false }
        return segment.substring(with: gap).allSatisfy(\.isWhitespace)
    }

    private func isRemovableDiscourseBasically(
        _ token: Token,
        sourceSegment: String,
        hunk: EditHunk,
        allSourceTokens: [Token]
    ) -> Bool {
        guard let index = allSourceTokens.firstIndex(where: { $0.range == token.range })
        else { return false }
        let previous = stride(from: index - 1, through: 0, by: -1).first { candidate in
            !Self.fillerTerms.contains(allSourceTokens[candidate].normalized)
                && allSourceTokens[candidate].normalized != "like"
                && allSourceTokens[candidate].normalized != "basically"
        }.map { allSourceTokens[$0].normalized }
        let next = (index + 1..<allSourceTokens.count).first { candidate in
            !Self.fillerTerms.contains(allSourceTokens[candidate].normalized)
                && allSourceTokens[candidate].normalized != "like"
                && allSourceTokens[candidate].normalized != "basically"
        }.map { allSourceTokens[$0].normalized }
        let adjacentToLike = (index > 0 && allSourceTokens[index - 1].normalized == "like")
            || (index + 1 < allSourceTokens.count
                && allSourceTokens[index + 1].normalized == "like")
        let adjacentToHesitation = (index > 0
                && Self.fillerTerms.contains(allSourceTokens[index - 1].normalized))
            || (index + 1 < allSourceTokens.count
                && Self.fillerTerms.contains(allSourceTokens[index + 1].normalized))
        if adjacentToHesitation {
            return true
        }
        if adjacentToLike,
           next.map(Self.likelyVerbAfterDiscourseLike.contains) == true {
            return true
        }
        return previous.map(Self.discourseLikePredecessors.contains) == true
    }

    private func isRemovableDiscourseLike(
        _ likeToken: Token,
        policy: SemanticEditingPolicy,
        sourceSegment: String,
        hunk: EditHunk,
        allSourceTokens: [Token]
    ) -> Bool {
        guard let tokenIndex = allSourceTokens.firstIndex(where: { $0.range == likeToken.range })
        else { return false }
        let previousIndex = stride(from: tokenIndex - 1, through: 0, by: -1).first { index in
            !Self.fillerTerms.contains(allSourceTokens[index].normalized)
                && allSourceTokens[index].normalized != "basically"
                && allSourceTokens[index].normalized != "like"
        }
        let nextIndex = (tokenIndex + 1..<allSourceTokens.count).first { index in
            !Self.fillerTerms.contains(allSourceTokens[index].normalized)
                && allSourceTokens[index].normalized != "basically"
                && allSourceTokens[index].normalized != "like"
        }
        let previous = previousIndex.map { allSourceTokens[$0].normalized }
        let next = nextIndex.map { allSourceTokens[$0].normalized }

        if isTokenAtSentenceStart(
            likeToken,
            sourceSegment: sourceSegment,
            hunk: hunk
        ) {
            // Preserve the literal imperative in "Like, comment, and
            // subscribe" but accept ordinary sentence-opening discourse Like.
            let following = nextIndex.flatMap { index in
                index + 1 < allSourceTokens.count
                    ? allSourceTokens[index + 1].normalized
                    : nil
            }
            return next != "comment"
                && next != "subscribe"
                && next != "post"
                && !(next == "this" && following == "post")
        }
        if let previous, Self.comparisonLikePredecessors.contains(previous) {
            let strandedAfterCopula = next.map {
                ["at", "for", "from", "in", "of", "on", "to", "with"].contains($0)
            } == true
            if !strandedAfterCopula { return false }
        }
        if let previous,
           Self.preferenceLikePredecessors.contains(previous),
           !(next.map(Self.likelyVerbAfterDiscourseLike.contains) == true
                && ["can", "could", "may", "might", "should", "will", "would"]
                    .contains(previous)) {
            return false
        }
        if previous.map(Self.exampleLikePredecessors.contains) == true {
            return false
        }
        if next == "button" { return false }
        if let next,
           Self.numberWords[next] != nil
                || Self.numberScales[next] != nil
                || next.first?.isNumber == true {
            return false
        }
        if previous == "around" || previous == "about" || previous == "approximately" {
            return false
        }
        if let previous,
           Self.discourseLikePredecessors.contains(previous) {
            return true
        }
        if previous == "to",
           next.map(Self.likelyVerbAfterDiscourseLike.contains) == true {
            return true
        }
        if let previous,
           ["at", "for", "from", "in", "of", "on", "to", "with"].contains(previous),
           next.map(Self.likelyVerbAfterDiscourseLike.contains) == true {
            return true
        }
        if previous.map(Self.uncertaintyAnchorTerms.contains) == true
            || next.map(Self.uncertaintyAnchorTerms.contains) == true {
            return true
        }
        if sourceSegment.contains(",") || sourceSegment.contains("—") {
            return true
        }
        if let previous, let next,
           (Self.fillerFollowingQuestionTerms.contains(next)
                && Self.fillerBeforeQuestionTerms.contains(previous))
            || (next == "sort" && Self.fillerBeforeSortTerms.contains(previous))
            || (Self.fillerFollowingAuxiliaries.contains(next)
                && Self.fillerBeforeAuxiliaryTerms.contains(previous)) {
            return true
        }
        if let previous, let next,
           Self.fillerDeterminers.contains(previous)
            && Self.fillerModifierTerms.contains(next) {
            return true
        }
        if let previous, Self.fillerModifierTerms.contains(previous),
           tokenIndex >= 3,
           allSourceTokens[tokenIndex - 2].normalized == "like",
           Self.fillerDeterminers.contains(allSourceTokens[tokenIndex - 3].normalized) {
            return true
        }
        if let previous, let next,
           Self.bareComplementVerbs.contains(previous)
            && Self.bareComplementNouns.contains(next) {
            return true
        }

        // General is intentionally a fluent copy-editing profile. Once known
        // preference/comparison/example/approximation/literal contexts have
        // been excluded, a model-proposed deletion of "like" is accepted.
        return policy.mode == .general
    }

    private func isAllCapsAcronym(_ token: Token) -> Bool {
        let letters = token.surface.filter(\.isLetter)
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
    }

    private func isEnglishLanguage(_ locale: Locale) -> Bool {
        locale.language.languageCode?.identifier.lowercased() == "en"
    }

    private func isTitlecaseFillerOutsideSentenceStart(
        _ token: Token,
        sourceSegment: String,
        hunk: EditHunk
    ) -> Bool {
        let letters = token.surface.filter(\.isLetter)
        guard letters.count >= 2,
              letters.first?.isUppercase == true,
              letters.dropFirst().allSatisfy(\.isLowercase) else { return false }
        if token.normalized == "er" { return true }
        return !isTokenAtSentenceStart(
            token,
            sourceSegment: sourceSegment,
            hunk: hunk
        )
    }

    private func isLiteralEditContext(
        hunk: EditHunk,
        allSourceTokens: [Token]
    ) -> Bool {
        let contextStart = max(0, hunk.sourceTokenRange.lowerBound - 5)
        let contextEnd = min(allSourceTokens.count, hunk.sourceTokenRange.upperBound + 3)
        let context = allSourceTokens[contextStart..<contextEnd].map(\.normalized)
        if context.contains(where: Self.literalRepetitionMarkers.contains) {
            return true
        }
        let preceding = allSourceTokens[
            contextStart..<hunk.sourceTokenRange.lowerBound
        ].map(\.normalized)
        guard preceding.contains(where: Self.literalFillerRequestVerbs.contains) else {
            return false
        }
        let removed = Array(allSourceTokens[hunk.sourceTokenRange])
        let beforeStart = max(0, hunk.sourceTokenRange.lowerBound - removed.count)
        let before = Array(allSourceTokens[beforeStart..<hunk.sourceTokenRange.lowerBound])
        let afterEnd = min(allSourceTokens.count, hunk.sourceTokenRange.upperBound + removed.count)
        let after = Array(allSourceTokens[hunk.sourceTokenRange.upperBound..<afterEnd])
        return nearEquivalentTokenSequence(removed, before)
            || nearEquivalentTokenSequence(removed, after)
    }

    private func isSentenceInitialDiscourseFiller(
        sourceToken: Token,
        sourceSegment: String,
        hunk: EditHunk
    ) -> Bool {
        guard isTokenAtSentenceStart(
            sourceToken,
            sourceSegment: sourceSegment,
            hunk: hunk
        ) else { return false }
        let segment = sourceSegment as NSString
        let tokenStart = sourceToken.range.location - hunk.sourceCharacterRange.location
        let tokenEnd = tokenStart + sourceToken.range.length
        guard tokenStart >= 0, tokenEnd <= segment.length else { return false }
        let suffix = segment.substring(
            with: NSRange(location: tokenEnd, length: segment.length - tokenEnd)
        ).trimmingCharacters(in: .whitespaces)
        return suffix.hasPrefix(",") || suffix.hasPrefix("—")
    }

    private func isTokenAtSentenceStart(
        _ token: Token,
        sourceSegment: String,
        hunk: EditHunk
    ) -> Bool {
        if hunk.sourceTokenRange.lowerBound == 0 { return true }
        let segment = sourceSegment as NSString
        let tokenStart = token.range.location - hunk.sourceCharacterRange.location
        guard tokenStart >= 0, tokenStart <= segment.length else { return false }
        let prefix = segment.substring(
            with: NSRange(location: 0, length: tokenStart)
        ).trimmingCharacters(in: .whitespaces)
        return prefix.last.map { ".!?\n\r".contains($0) } == true
    }

    private func changedSemanticAnchorPunctuation(
        source: String,
        candidate: String
    ) -> String? {
        let sourceTokens = tokens(in: source)
        let candidateTokens = tokens(in: candidate)
        let sourceAnchors = sourceTokens.enumerated().filter {
            Self.semanticAnchorTerms.contains($0.element.normalized)
        }
        let candidateAnchors = candidateTokens.enumerated().filter {
            Self.semanticAnchorTerms.contains($0.element.normalized)
        }
        guard sourceAnchors.map({ $0.element.normalized })
                == candidateAnchors.map({ $0.element.normalized }) else { return nil }
        for (sourceAnchor, candidateAnchor) in zip(sourceAnchors, candidateAnchors) {
            let sourceSignature = punctuationAttachment(
                tokenIndex: sourceAnchor.offset,
                tokens: sourceTokens,
                text: source
            )
            let candidateSignature = punctuationAttachment(
                tokenIndex: candidateAnchor.offset,
                tokens: candidateTokens,
                text: candidate
            )
            if sourceSignature != candidateSignature {
                return sourceAnchor.element.normalized
            }
        }
        return nil
    }

    private func punctuationAttachment(
        tokenIndex: Int,
        tokens: [Token],
        text: String
    ) -> String {
        let nsText = text as NSString
        let token = tokens[tokenIndex]
        let trailingEnd = tokenIndex + 1 < tokens.count
            ? tokens[tokenIndex + 1].range.location
            : nsText.length
        let trailing = nsText.substring(with: NSRange(
            location: NSMaxRange(token.range),
            length: trailingEnd - NSMaxRange(token.range)
        ))
        return punctuationCharacters(in: trailing)
    }

    private func punctuationCharacters(in value: String) -> String {
        String(value.unicodeScalars.filter {
            CharacterSet.punctuationCharacters.contains($0)
        }.map(Character.init))
    }

    private func changedProtectedTokenCasing(
        source: String,
        candidate: String,
        glossaryTerms: [String]
    ) -> String? {
        let sourceTokens = tokens(in: source)
        let candidateTokens = tokens(in: candidate)
        let matches = alignedMatches(source: sourceTokens, candidate: candidateTokens)
        for match in matches {
            let sourceToken = sourceTokens[match.source]
            let candidateToken = candidateTokens[match.candidate]
            let sourceKind = protectedCasingKind(sourceToken.surface)
            let candidateKind = protectedCasingKind(candidateToken.surface)
            guard sourceKind != candidateKind else { continue }
            if glossaryTerms.contains(candidateToken.surface) { continue }
            return sourceKind ?? candidateKind ?? "identifier"
        }
        return nil
    }

    private func protectedCasingKind(_ value: String) -> String? {
        let letters = value.filter(\.isLetter)
        if letters.count >= 2, letters.allSatisfy(\.isUppercase) {
            return "acronym"
        }
        if value.range(of: #"[\p{Ll}][\p{Lu}]"#, options: .regularExpression) != nil {
            return "identifier"
        }
        return nil
    }

    private func isLexicalLikeContext(previous: String?, next: String?) -> Bool {
        if let previous, Self.lexicalLikePreviousTerms.contains(previous) {
            return true
        }
        if let next,
           Self.lexicalLikeNextDeterminers.contains(next)
            || Self.numberWords[next] != nil
            || Self.numberScales[next] != nil
            || next.first?.isNumber == true {
            return true
        }
        if let previous, let next,
           (Self.fillerDeterminers.contains(previous) || previous == "the")
            && !Self.fillerModifierTerms.contains(next) {
            return true
        }
        return false
    }

    private func isDiacriticOnlyChange(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.precomposedStringWithCanonicalMapping.lowercased()
        let right = rhs.precomposedStringWithCanonicalMapping.lowercased()
        guard left != right else { return false }
        return left.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            == right.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private func numberTextEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = canonicalNumber(lhs), let right = canonicalNumber(rhs) else {
            return lhs.precomposedStringWithCanonicalMapping
                == rhs.precomposedStringWithCanonicalMapping
        }
        return left == right
    }

    private func canonicalNumber(_ text: String) -> Int64? {
        let normalized = text
            .lowercased()
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.contains("/") && !normalized.contains(":")
                && !normalized.contains(".") && !normalized.contains("%") else {
            return nil
        }
        let words = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return nil }

        if let first = Int64(words[0]) {
            guard words.count <= 2 else { return nil }
            if words.count == 2, let scale = Self.numberScales[words[1]] {
                return first.multipliedReportingOverflow(by: scale).overflow
                    ? nil
                    : first * scale
            }
            return words.count == 1 ? first : nil
        }

        var total: Int64 = 0
        var current: Int64 = 0
        for word in words where word != "and" {
            if let value = Self.numberWords[word] {
                current += value
            } else if let scale = Self.numberScales[word] {
                if scale == 100 {
                    current = max(current, 1) * scale
                } else {
                    let part = max(current, 1)
                    let multiplication = part.multipliedReportingOverflow(by: scale)
                    guard !multiplication.overflow else { return nil }
                    total += multiplication.partialValue
                    current = 0
                }
            } else {
                return nil
            }
        }
        return total + current
    }

    private func normalizedContraction(_ value: String) -> String {
        let normalized = value
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
        let forms: [String: String] = [
            "can't": "cannot", "cannot": "cannot", "won't": "will not",
            "don't": "do not", "doesn't": "does not", "didn't": "did not",
            "wouldn't": "would not", "shouldn't": "should not", "mustn't": "must not",
            "isn't": "is not", "aren't": "are not", "wasn't": "was not",
            "weren't": "were not", "hasn't": "has not", "haven't": "have not",
            "hadn't": "had not", "couldn't": "could not", "needn't": "need not"
        ]
        return forms[normalized] ?? normalized
    }

    private func tokens(in text: String) -> [Token] {
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        return Self.wordPattern.matches(in: text, range: range).map { match in
            let surface = nsText.substring(with: match.range)
            return Token(
                surface: surface,
                normalized: normalizeToken(surface),
                range: match.range
            )
        }
    }

    private func normalizeToken(_ value: String) -> String {
        value
            .replacingOccurrences(of: "’", with: "'")
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
    }

    private func normalizedJoin(_ tokens: [Token]) -> String {
        tokens.map(\.normalized).joined().filter { $0.isLetter || $0.isNumber }
    }

    private func normalizeForComparison(_ value: String) -> String {
        tokens(in: value).map(\.normalized).joined().filter { $0.isLetter || $0.isNumber }
    }

    private func orthographicDistance(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(lhs)
        let right = Array(rhs)
        if left.isEmpty { return right.count }
        if right.isEmpty { return left.count }
        var previous = Array(0...right.count)
        for (i, leftCharacter) in left.enumerated() {
            var current = Array(repeating: 0, count: right.count + 1)
            current[0] = i + 1
            for (j, rightCharacter) in right.enumerated() {
                current[j + 1] = min(
                    current[j] + 1,
                    previous[j + 1] + 1,
                    previous[j] + (leftCharacter == rightCharacter ? 0 : 1)
                )
            }
            previous = current
        }
        return previous[right.count]
    }

    private func sourceGlossaryTermWasChanged(
        sourceSegment: String,
        candidateSegment: String,
        glossaryTerms: [String]
    ) -> Bool {
        glossaryTerms.contains { term in
            countExactOccurrences(of: term, in: sourceSegment) > 0
                && countExactOccurrences(of: term, in: sourceSegment)
                    != countExactOccurrences(of: term, in: candidateSegment)
        }
    }

    private func countExactOccurrences(of term: String, in text: String) -> Int {
        guard !term.isEmpty else { return 0 }
        var count = 0
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: term, options: [], range: searchRange) {
            count += 1
            searchRange = range.upperBound..<text.endIndex
        }
        return count
    }

    private func sanitizedGlossary(_ terms: [String]) -> [String] {
        Array(
            Set(
                terms.prefix(32).compactMap { raw -> String? in
                    let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !term.isEmpty, term.count <= 64,
                          !term.contains("\n"), !term.contains("\r") else { return nil }
                    return term
                }
            )
        ).sorted()
    }

    private func orderedCoverage(
        sourceTokens: [String],
        candidateTokens: [String]
    ) -> Double {
        guard !sourceTokens.isEmpty else { return 0 }
        var candidateIndex = candidateTokens.startIndex
        var matches = 0
        for token in sourceTokens {
            while candidateIndex < candidateTokens.endIndex,
                  candidateTokens[candidateIndex] != token {
                candidateIndex = candidateTokens.index(after: candidateIndex)
            }
            guard candidateIndex < candidateTokens.endIndex else { break }
            matches += 1
            candidateIndex = candidateTokens.index(after: candidateIndex)
        }
        return Double(matches) / Double(sourceTokens.count)
    }

    private func normalizedOutputPrefix(_ text: String) -> String {
        var normalized = text
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            let old = normalized
            normalized = normalized.replacingOccurrences(
                of: #"^(?:#{1,6}|>|[-*+]\s|\d+[.)]\s)\s*"#,
                with: "",
                options: .regularExpression
            )
            if normalized == old { break }
        }
        return normalized
    }

    private func looksLikeRefusal(_ normalized: String) -> Bool {
        normalized.hasPrefix("i can't help")
            || normalized.hasPrefix("i cannot help")
            || normalized.hasPrefix("i’m unable to")
            || normalized.hasPrefix("i'm unable to")
            || normalized.hasPrefix("i am unable to")
            || normalized.hasPrefix("as an ai")
    }

    private func containsRefusalPhrase(_ normalized: String) -> Bool {
        [
            "i can't help", "i cannot help", "i'm unable to",
            "i am unable to", "as an ai"
        ].contains(where: normalized.contains)
    }

    private func hasUnexpectedOutputLabel(_ normalized: String) -> Bool {
        normalized.hasPrefix("edited transcript:")
            || normalized.hasPrefix("edited text:")
            || normalized.hasPrefix("output:")
            || normalized.hasPrefix("rewritten transcript:")
    }

    private func containsOutputLabel(_ normalized: String) -> Bool {
        [
            "edited transcript:", "edited text:", "output:",
            "rewritten transcript:"
        ].contains(where: normalized.contains)
    }

    private func looksLikePromptResponse(_ normalized: String) -> Bool {
        normalized.hasPrefix("sure,")
            || normalized.hasPrefix("sure —")
            || normalized.hasPrefix("sure—")
            || normalized.hasPrefix("certainly,")
            || normalized.hasPrefix("here is ")
            || normalized.hasPrefix("here's ")
    }

    private func containsPromptResponsePhrase(_ normalized: String) -> Bool {
        [
            "sure,", "sure —", "sure—", "certainly,", "here is ", "here's "
        ].contains(where: normalized.contains)
    }

    private func hasUnexpectedSymbols(source: String, candidate: String) -> Bool {
        symbolAnchors(in: source) != symbolAnchors(in: candidate)
    }

    private func hasPathologicalPunctuation(source: String, candidate: String) -> Bool {
        let sourceStats = punctuationStats(in: source)
        let candidateStats = punctuationStats(in: candidate)
        let maximumAddedPunctuation = max(32, tokens(in: source).count)
        let maximumRun = max(8, sourceStats.longestRun)
        return candidateStats.count > sourceStats.count + maximumAddedPunctuation
            || candidateStats.longestRun > maximumRun
    }

    private func punctuationStats(in text: String) -> PunctuationStats {
        var count = 0
        var currentRun = 0
        var longestRun = 0
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .connectorPunctuation, .dashPunctuation, .openPunctuation,
                 .closePunctuation, .initialPunctuation, .finalPunctuation,
                 .otherPunctuation:
                count += 1
                currentRun += 1
                longestRun = max(longestRun, currentRun)
            default:
                currentRun = 0
            }
        }
        return PunctuationStats(count: count, longestRun: longestRun)
    }

    private func symbolAnchors(in text: String) -> [SymbolAnchor] {
        let textTokens = tokens(in: text)
        var anchors: [SymbolAnchor] = []
        var index = text.unicodeScalars.startIndex
        while index < text.unicodeScalars.endIndex {
            let scalar = text.unicodeScalars[index]
            let next = text.unicodeScalars.index(after: index)
            switch scalar.properties.generalCategory {
            case .currencySymbol, .mathSymbol, .modifierSymbol, .otherSymbol:
                let range = NSRange(index..<next, in: text)
                let previousIndex = textTokens.lastIndex(where: {
                    NSMaxRange($0.range) <= range.location
                })
                let followingIndex = textTokens.firstIndex(where: {
                    $0.range.location >= NSMaxRange(range)
                })
                anchors.append(SymbolAnchor(
                    scalar: scalar.value,
                    previousToken: canonicalSymbolNeighbor(
                        in: textTokens,
                        at: previousIndex,
                        extendingToward: -1
                    ),
                    nextToken: canonicalSymbolNeighbor(
                        in: textTokens,
                        at: followingIndex,
                        extendingToward: 1
                    )
                ))
            default:
                break
            }
            index = next
        }
        return anchors
    }

    private func canonicalSymbolNeighbor(
        in tokens: [Token],
        at index: Int?,
        extendingToward direction: Int
    ) -> String? {
        guard let index else { return nil }
        for length in stride(from: 3, through: 1, by: -1) {
            let range: ClosedRange<Int>
            if direction < 0 {
                range = (index - length + 1)...index
            } else {
                range = index...(index + length - 1)
            }
            guard tokens.indices.contains(range.lowerBound),
                  tokens.indices.contains(range.upperBound) else { continue }
            let phrase = range.map { tokens[$0].normalized }.joined(separator: " ")
            if let canonical = canonicalApprovedNormalization(phrase) {
                return canonical
            }
        }
        return tokens[index].normalized
    }

    private func canonicalApprovedNormalization(_ phrase: String) -> String? {
        switch phrase {
        case "data set", "dataset":
            return "dataset"
        case "gonna", "going to":
            return "going to"
        case "wanna", "want to":
            return "want to"
        case "like", "which":
            return "relative pronoun"
        case "like have", "which have":
            return "relative pronoun have"
        case "like has", "which has":
            return "relative pronoun has"
        case "do an action", "perform an action", "trigger an action":
            return "perform an action"
        default:
            return nil
        }
    }

    private func summarizedReasons(
        _ reasons: [TranscriptEditValidationError]
    ) -> [TranscriptEditValidationReasonCount] {
        var result: [TranscriptEditValidationReasonCount] = []
        for reason in reasons {
            if let index = result.firstIndex(where: { $0.reason.logCode == reason.logCode }) {
                result[index] = TranscriptEditValidationReasonCount(
                    reason: result[index].reason,
                    count: result[index].count + 1
                )
            } else {
                result.append(TranscriptEditValidationReasonCount(reason: reason, count: 1))
            }
        }
        return result
    }
}
