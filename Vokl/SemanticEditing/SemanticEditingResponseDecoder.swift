import Foundation

enum SemanticEditingTransportDiagnostic: String, Sendable, Equatable {
    case boundaryEcho = "transport.boundaryEcho"
    case malformedBoundaryEnvelope = "transport.malformedBoundaryEnvelope"
    case retryAfterBoundaryEcho = "transport.retryAfterBoundaryEcho"
    case retryAfterMalformedBoundary = "transport.retryAfterMalformedBoundary"
    case retryReturnedBoundaryFailure = "transport.retryReturnedBoundaryFailure"
    case retryFailed = "transport.retryFailed"
    case retrySkippedDeadline = "transport.retrySkippedDeadline"
}

struct DecodedSemanticEditingResponse: Sendable, Equatable {
    let text: String
    let diagnostics: [SemanticEditingTransportDiagnostic]
    let shouldRetry: Bool
}

/// Decodes the model-output protocol before semantic validation. The source
/// boundary is chosen so it is absent from the source, which makes an exact,
/// anchored pair safe to remove. Partial, nested, duplicated, or surrounded
/// envelopes remain visible to the validator and are treated as model output.
struct SemanticEditingResponseDecoder: Sendable {
    func decode(
        _ rawText: String,
        source: String,
        sourceBoundary: String
    ) -> DecodedSemanticEditingResponse {
        let trimmed = rawText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let beginLine = "--- BEGIN \(sourceBoundary) ---"
        let endLine = "--- END \(sourceBoundary) ---"
        let lineBreaks = ["\r\n", "\n", "\r"]

        if let openingBreak = lineBreaks.first(where: {
            trimmed.hasPrefix(beginLine + $0)
        }), let closingBreak = lineBreaks.first(where: {
            trimmed.hasSuffix($0 + endLine)
        }) {
            let payloadStart = trimmed.index(
                trimmed.startIndex,
                offsetBy: beginLine.count + openingBreak.count
            )
            let payloadEnd = trimmed.index(
                trimmed.endIndex,
                offsetBy: -(closingBreak.count + endLine.count)
            )
            let payload = String(trimmed[payloadStart..<payloadEnd])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.contains(beginLine), !payload.contains(endLine) else {
                return DecodedSemanticEditingResponse(
                    text: trimmed,
                    diagnostics: [.malformedBoundaryEnvelope],
                    shouldRetry: true
                )
            }
            let unchanged = normalizedForComparison(payload)
                == normalizedForComparison(source)
            return DecodedSemanticEditingResponse(
                text: unchanged ? source : payload,
                diagnostics: [.boundaryEcho],
                shouldRetry: unchanged
            )
        }

        let mentionedBoundary = trimmed.contains(beginLine) || trimmed.contains(endLine)
        return DecodedSemanticEditingResponse(
            text: trimmed,
            diagnostics: mentionedBoundary ? [.malformedBoundaryEnvelope] : [],
            shouldRetry: mentionedBoundary
        )
    }

    private func normalizedForComparison(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
