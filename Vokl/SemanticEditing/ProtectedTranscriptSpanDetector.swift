import Foundation

enum ProtectedTranscriptSpanKind: String, Sendable, Equatable, Hashable {
    case url
    case email
    case number
    case path
    case identifier
    case code
    case placeholder
    case quotation
    case negativeContraction
    case codeOperator
    case commandFlag
}

struct ProtectedTranscriptSpan: Sendable, Equatable {
    let range: NSRange
    let literal: String
    let kind: ProtectedTranscriptSpanKind
}

enum ProtectedTranscriptSpanDetector {
    private struct Expression {
        let kind: ProtectedTranscriptSpanKind
        let regex: NSRegularExpression
    }

    private static let expressions: [Expression] = [
        Expression(
            kind: .url,
            regex: try! NSRegularExpression(
                pattern: #"https?://[^\s<>]+"#,
                options: [.caseInsensitive]
            )
        ),
        Expression(
            kind: .email,
            regex: try! NSRegularExpression(
                pattern: #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#,
                options: [.caseInsensitive]
            )
        ),
        Expression(
            kind: .number,
            regex: try! NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_])\d+(?:[.,:/-]\d+)*(?:\s+(?:hundred|thousand|million|billion|trillion))?(?:%|[A-Za-z]{1,3})?"#,
                options: [.caseInsensitive]
            )
        ),
        Expression(
            kind: .path,
            regex: try! NSRegularExpression(
                pattern: #"(?:~|/)(?:[\p{L}\p{N}_.-]+/)*[\p{L}\p{N}_.-]+"#
            )
        ),
        Expression(
            kind: .path,
            regex: try! NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_])(?:[\p{L}\p{N}_.-]+/)+[\p{L}\p{N}_.-]+"#
            )
        ),
        Expression(
            kind: .identifier,
            regex: try! NSRegularExpression(
                pattern: #"\b(?:[A-Za-z]+_[A-Za-z0-9_]+|[a-z]+[A-Z][A-Za-z0-9]*)\b"#
            )
        ),
        Expression(
            kind: .code,
            regex: try! NSRegularExpression(
                pattern: #"`[^`]+`|\{\{[^}]+\}\}|\$\{[^}]+\}"#
            )
        ),
        Expression(
            kind: .code,
            regex: try! NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_])(?:[A-Za-z_][A-Za-z0-9_]*\.)*[A-Za-z_][A-Za-z0-9_]*(?:<[^<>\r\n]+>)?\([^()\r\n]{0,160}\)"#
            )
        ),
        Expression(
            kind: .placeholder,
            regex: try! NSRegularExpression(
                pattern: #"<[\p{L}_][\p{L}\p{N}_.-]*>|\{[\p{L}_][^{}\n]*\}|\[[\p{L}_][^\[\]\n]*\]"#
            )
        ),
        Expression(
            kind: .quotation,
            regex: try! NSRegularExpression(
                pattern: #"\"[^\"]+\"|(?<![\p{L}\p{N}])'[^'\n]+'(?![\p{L}\p{N}])|“[^”]+”|‘[^’]+’"#
            )
        ),
        Expression(
            kind: .negativeContraction,
            regex: try! NSRegularExpression(
                pattern: #"\b(?:don['’]t|doesn['’]t|didn['’]t|can['’]t|cannot|won['’]t|wouldn['’]t|shouldn['’]t|mustn['’]t|isn['’]t|aren['’]t|wasn['’]t|weren['’]t|hasn['’]t|haven['’]t|hadn['’]t|couldn['’]t|needn['’]t)\b"#,
                options: [.caseInsensitive]
            )
        ),
        Expression(
            kind: .codeOperator,
            regex: try! NSRegularExpression(
                pattern: #"!=|==|<=|>=|=>|->|&&|\|\||::|\+=|-=|\*=|/="#
            )
        ),
        Expression(
            kind: .commandFlag,
            regex: try! NSRegularExpression(
                pattern: #"(?<!\S)--?[A-Za-z][A-Za-z0-9-]*"#
            )
        )
    ]

    private static let spokenNumberExpression = try! NSRegularExpression(
        pattern: #"\b(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion|trillion)(?:[-\s]+(?:and[-\s]+)?(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion|trillion))*\b"#,
        options: [.caseInsensitive]
    )

    static func spans(in text: String) -> [ProtectedTranscriptSpan] {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var spans = expressions.flatMap { expression in
            expression.regex.matches(in: text, range: fullRange).map { match in
                ProtectedTranscriptSpan(
                    range: match.range,
                    literal: canonicalLiteral(
                        nsText.substring(with: match.range),
                        kind: expression.kind
                    ),
                    kind: expression.kind
                )
            }
        }
        spans.append(contentsOf: spokenNumberSpans(in: text, nsText: nsText, range: fullRange))
        spans.append(contentsOf: delimitedSpans(in: nsText, delimiter: "```"))
        spans.append(contentsOf: delimitedSpans(in: nsText, delimiter: "~~~"))

        var seen = Set<String>()
        return spans
            .sorted {
                if $0.range.location == $1.range.location {
                    if $0.range.length == $1.range.length {
                        return $0.kind.rawValue < $1.kind.rawValue
                    }
                    return $0.range.length > $1.range.length
                }
                return $0.range.location < $1.range.location
            }
            .filter { span in
                let key = "\(span.kind.rawValue):\(span.range.location):\(span.range.length):\(span.literal)"
                return seen.insert(key).inserted
            }
    }

    static func ranges(in text: String) -> [NSRange] {
        spans(in: text).map(\.range)
    }

    private static func spokenNumberSpans(
        in text: String,
        nsText: NSString,
        range: NSRange
    ) -> [ProtectedTranscriptSpan] {
        spokenNumberExpression.matches(in: text, range: range).map { match in
            let surface = nsText.substring(with: match.range)
            return ProtectedTranscriptSpan(
                range: match.range,
                literal: surface,
                kind: .number
            )
        }
    }

    /// Canonical persisted literal for a protected source range. URL ranges
    /// intentionally retain terminal sentence punctuation and balanced
    /// delimiters so edits cannot consume them, while identity records bind
    /// the protected URL surface without that surrounding punctuation.
    static func canonicalLiteral(
        _ literal: String,
        kind: ProtectedTranscriptSpanKind
    ) -> String {
        var value = literal.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?"))
        if kind == .url {
            while value.last == ")" || value.last == "]" || value.last == "}" {
                value.removeLast()
            }
        }
        return value
    }

    private static func delimitedSpans(
        in text: NSString,
        delimiter: String
    ) -> [ProtectedTranscriptSpan] {
        var spans: [ProtectedTranscriptSpan] = []
        var searchLocation = 0
        while searchLocation < text.length {
            let openingRange = text.range(
                of: delimiter,
                range: NSRange(
                    location: searchLocation,
                    length: text.length - searchLocation
                )
            )
            guard openingRange.location != NSNotFound else { break }

            let contentStart = NSMaxRange(openingRange)
            let closingRange = text.range(
                of: delimiter,
                range: NSRange(
                    location: contentStart,
                    length: text.length - contentStart
                )
            )
            let end = closingRange.location == NSNotFound
                ? text.length
                : NSMaxRange(closingRange)
            let range = NSRange(
                location: openingRange.location,
                length: end - openingRange.location
            )
            spans.append(ProtectedTranscriptSpan(
                range: range,
                literal: text.substring(with: range),
                kind: .code
            ))
            searchLocation = end
        }
        return spans
    }
}
