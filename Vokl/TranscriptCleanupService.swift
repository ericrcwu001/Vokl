import Foundation

/// Performs fast, deterministic cleanup that is safe to run before any future
/// semantic editing stage.
struct TranscriptCleanupService: Sendable {
    static let shared = TranscriptCleanupService()

    private static let fillerPattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_@/.-])(?:[Uu]m+|[Uu]h+|[Uu]hm+|[Ee]rm+|[Ee]r+|[Hh]mm+)(?![\p{L}\p{N}_@/-]|\.[\p{L}\p{N}])"#
    )
    private static let repeatedHorizontalWhitespace = try! NSRegularExpression(
        pattern: #"[ \t]{2,}"#
    )
    private static let whitespaceBeforePunctuation = try! NSRegularExpression(
        pattern: #"[ \t]+([,.;:!?])"#
    )
    private static let leadingOrphanedPunctuation = try! NSRegularExpression(
        pattern: #"^[ \t]*[,.;:!?]+[ \t]*"#
    )
    private static let repeatedSeparators = try! NSRegularExpression(
        pattern: #"([,;:])(?:[ \t]*[,;:])+"#
    )
    private static let separatorBeforeTerminalPunctuation = try! NSRegularExpression(
        pattern: #"[,;:][ \t]*([.!?])"#
    )
    private static let trailingOrphanedSeparator = try! NSRegularExpression(
        pattern: #"[,;:]+[ \t]*$"#
    )
    private static let emptyParentheses = try! NSRegularExpression(
        pattern: #"\([ \t]*\)"#
    )

    /// Removes common English hesitation sounds without attempting to rewrite
    /// phrasing or infer intent. Unsupported and auto-detected languages are
    /// returned unchanged because words such as "um" are meaningful elsewhere.
    func clean(_ transcript: String, languageCode: String) -> String {
        guard isEnglish(languageCode), containsFiller(in: transcript) else {
            return transcript
        }

        let normalizedTranscript = transcript
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let cleanedLines = normalizedTranscript
            .components(separatedBy: "\n")
            .map(cleanLine)

        return cleanedLines
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isEnglish(_ languageCode: String) -> Bool {
        let normalized = languageCode
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        return normalized == "en" || normalized.hasPrefix("en-")
    }

    private func containsFiller(in text: String) -> Bool {
        Self.fillerPattern.firstMatch(in: text, range: fullRange(of: text)) != nil
    }

    private func cleanLine(_ line: String) -> String {
        guard let firstMatch = Self.fillerPattern.firstMatch(
            in: line,
            range: fullRange(of: line)
        ) else {
            return line
        }

        let firstContentLocation = (line as NSString)
            .rangeOfCharacter(from: .whitespacesAndNewlines.inverted)
            .location
        let removedLeadingFiller = firstMatch.range.location == firstContentLocation

        var result = replace(in: line, matching: Self.fillerPattern, with: "")
        result = replace(in: result, matching: Self.emptyParentheses, with: "")
        result = replace(in: result, matching: Self.whitespaceBeforePunctuation, with: "$1")
        result = replace(in: result, matching: Self.leadingOrphanedPunctuation, with: "")
        result = replace(in: result, matching: Self.repeatedSeparators, with: "$1")
        result = replace(in: result, matching: Self.separatorBeforeTerminalPunctuation, with: "$1")
        result = replace(in: result, matching: Self.trailingOrphanedSeparator, with: "")
        result = replace(in: result, matching: Self.repeatedHorizontalWhitespace, with: " ")
        result = result.trimmingCharacters(in: .whitespaces)

        return removedLeadingFiller ? capitalizingFirstWordIfSafe(result) : result
    }

    private func capitalizingFirstWordIfSafe(_ text: String) -> String {
        guard let firstLetterIndex = text.firstIndex(where: \.isLetter) else {
            return text
        }

        let firstWord = text[firstLetterIndex...].prefix(while: \.isLetter)
        guard let firstLetter = firstWord.first,
              firstLetter.isLowercase,
              !firstWord.dropFirst().contains(where: \.isUppercase) else {
            return text
        }

        var result = text
        result.replaceSubrange(
            firstLetterIndex...firstLetterIndex,
            with: String(firstLetter).uppercased()
        )
        return result
    }

    private func replace(
        in text: String,
        matching expression: NSRegularExpression,
        with replacement: String
    ) -> String {
        expression.stringByReplacingMatches(
            in: text,
            range: fullRange(of: text),
            withTemplate: replacement
        )
    }

    private func fullRange(of text: String) -> NSRange {
        NSRange(location: 0, length: (text as NSString).length)
    }
}
