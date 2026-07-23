import Foundation

enum TranscriptChunkBoundary: Int, Sendable, Equatable {
    case documentEnd = 0
    case sentence = 1
    case line = 2
    case paragraph = 3
}

struct TranscriptChunk: Sendable, Equatable {
    let source: String
    let separatorAfter: String
    let boundaryAfter: TranscriptChunkBoundary
}

struct TranscriptChunkPlan: Sendable, Equatable {
    let leadingSeparator: String
    let chunks: [TranscriptChunk]

    func assemble(_ editedChunks: [String]) -> String {
        guard editedChunks.count == chunks.count else { return reconstructedSource }
        var result = leadingSeparator
        for (edited, chunk) in zip(editedChunks, chunks) {
            result += edited
            result += chunk.separatorAfter
        }
        return result
    }

    var reconstructedSource: String {
        assemble(chunks.map(\.source))
    }
}

struct TranscriptChunker: Sendable {
    let maximumChunks: Int

    init(maximumChunks: Int = 8) {
        self.maximumChunks = maximumChunks
    }

    func plan(
        for text: String,
        maximumEstimatedTokens: Int,
        atomicRanges: [NSRange] = []
    ) throws -> TranscriptChunkPlan {
        guard maximumEstimatedTokens > 0 else {
            throw SemanticEditingError.tooLong
        }
        guard !text.isEmpty else {
            return TranscriptChunkPlan(leadingSeparator: "", chunks: [])
        }

        let leadingEnd = text.firstIndex(where: { !$0.isWhitespace }) ?? text.endIndex
        let leadingSeparator = String(text[..<leadingEnd])
        guard leadingEnd < text.endIndex else {
            return TranscriptChunkPlan(leadingSeparator: text, chunks: [])
        }

        var cursor = leadingEnd
        var result: [TranscriptChunk] = []
        let protectedRanges = protectedBoundaryRanges(in: text) + atomicRanges

        while cursor < text.endIndex {
            let remaining = String(text[cursor...])
            if estimatedTokenCount(remaining) <= maximumEstimatedTokens {
                let (source, separator) = splitTrailingWhitespace(remaining)
                guard !source.isEmpty else { break }
                result.append(TranscriptChunk(
                    source: source,
                    separatorAfter: separator,
                    boundaryAfter: .documentEnd
                ))
                cursor = text.endIndex
                break
            }

            let candidates = boundaryCandidates(in: text, after: cursor)
                .filter { candidate in
                    candidate.contentEnd > cursor
                        && !isProtectedBoundary(
                            candidate.contentEnd,
                            in: text,
                            protectedRanges: protectedRanges
                        )
                        && estimatedTokenCount(String(text[cursor..<candidate.contentEnd]))
                            <= maximumEstimatedTokens
                }

            guard let boundary = candidates.max(by: { lhs, rhs in
                if lhs.contentEnd == rhs.contentEnd {
                    return lhs.kind.rawValue < rhs.kind.rawValue
                }
                return lhs.contentEnd < rhs.contentEnd
            }) else {
                // A semantic editor should not invent a join inside one
                // oversized sentence, quotation, code span, or dense run.
                throw SemanticEditingError.tooLong
            }

            let source = String(text[cursor..<boundary.contentEnd])
            guard !source.isEmpty else { throw SemanticEditingError.tooLong }
            result.append(TranscriptChunk(
                source: source,
                separatorAfter: String(text[boundary.contentEnd..<boundary.nextStart]),
                boundaryAfter: boundary.kind
            ))
            guard result.count < maximumChunks else {
                throw SemanticEditingError.tooLong
            }
            cursor = boundary.nextStart
        }

        guard result.count <= maximumChunks else {
            throw SemanticEditingError.tooLong
        }

        let plan = TranscriptChunkPlan(
            leadingSeparator: leadingSeparator,
            chunks: result
        )
        guard plan.reconstructedSource == text else {
            throw SemanticEditingError.tooLong
        }
        return plan
    }

    func estimatedTokenCount(_ text: String) -> Int {
        var asciiCount = 0
        var nonASCIIcount = 0

        for scalar in text.unicodeScalars {
            if scalar.value < 0x80 {
                asciiCount += 1
            } else {
                nonASCIIcount += 1
            }
        }

        // Count whitespace too. It is intentionally conservative for the
        // macOS 26.0–26.3 path where exact Foundation Models counting is not
        // available.
        return nonASCIIcount + Int(ceil(Double(asciiCount) / 2.0))
    }

    private struct BoundaryCandidate {
        let contentEnd: String.Index
        let nextStart: String.Index
        let kind: TranscriptChunkBoundary
    }

    private func boundaryCandidates(
        in text: String,
        after start: String.Index
    ) -> [BoundaryCandidate] {
        var candidates: [BoundaryCandidate] = []
        candidates.append(contentsOf: newlineCandidates(in: text, after: start))
        candidates.append(contentsOf: sentenceCandidates(in: text, after: start))
        return candidates
    }

    private func newlineCandidates(
        in text: String,
        after start: String.Index
    ) -> [BoundaryCandidate] {
        var result: [BoundaryCandidate] = []
        var search = start

        while let newline = text[search...].firstIndex(of: "\n") {
            var next = text.index(after: newline)
            while next < text.endIndex, text[next] == " " || text[next] == "\t" {
                next = text.index(after: next)
            }

            var kind: TranscriptChunkBoundary = .line
            if next < text.endIndex, text[next] == "\n" {
                kind = .paragraph
                while next < text.endIndex,
                      text[next] == " " || text[next] == "\t" || text[next] == "\n" {
                    next = text.index(after: next)
                }
            }

            let contentEnd = trimmingWhitespaceBackward(from: newline, in: text, lowerBound: start)
            if contentEnd > start, next < text.endIndex {
                result.append(BoundaryCandidate(
                    contentEnd: contentEnd,
                    nextStart: next,
                    kind: kind
                ))
            }
            search = next
            if search >= text.endIndex { break }
        }
        return result
    }

    private func sentenceCandidates(
        in text: String,
        after start: String.Index
    ) -> [BoundaryCandidate] {
        var result: [BoundaryCandidate] = []
        text.enumerateSubstrings(
            in: start..<text.endIndex,
            options: [.bySentences, .substringNotRequired]
        ) { _, range, _, _ in
            guard range.upperBound < text.endIndex else { return }
            let contentEnd = self.trimmingWhitespaceBackward(
                from: range.upperBound,
                in: text,
                lowerBound: start
            )
            var next = contentEnd
            while next < text.endIndex, text[next].isWhitespace {
                next = text.index(after: next)
            }
            guard contentEnd > start, next < text.endIndex else { return }
            result.append(BoundaryCandidate(
                contentEnd: contentEnd,
                nextStart: next,
                kind: .sentence
            ))
        }
        return result
    }

    private func trimmingWhitespaceBackward(
        from end: String.Index,
        in text: String,
        lowerBound: String.Index
    ) -> String.Index {
        var result = end
        while result > lowerBound {
            let previous = text.index(before: result)
            guard text[previous].isWhitespace else { break }
            result = previous
        }
        return result
    }

    private func splitTrailingWhitespace(_ text: String) -> (String, String) {
        guard let lastContent = text.lastIndex(where: { !$0.isWhitespace }) else {
            return ("", text)
        }
        let separatorStart = text.index(after: lastContent)
        return (String(text[..<separatorStart]), String(text[separatorStart...]))
    }

    private func protectedBoundaryRanges(in text: String) -> [NSRange] {
        ProtectedTranscriptSpanDetector.ranges(in: text)
    }

    private func isProtectedBoundary(
        _ boundary: String.Index,
        in text: String,
        protectedRanges: [NSRange]
    ) -> Bool {
        let location = NSRange(text.startIndex..<boundary, in: text).length
        return protectedRanges.contains {
            $0.location < location && location < NSMaxRange($0)
        }
    }
}
