import Foundation

// The production constant lives beside the model-facing service. Standalone
// candidate audits intentionally avoid linking that service and need only the
// snapshot identity version.
enum SemanticEditingPipelineVersion {
    static let v5 = "prompt-v5-ops"
}

// Lightweight stand-ins used only by the privacy-safe, standalone fixture
// analyzer. Production builds use the full gap formatter.
struct CandidateAuditFormattingResult {
    let text: String
    let rejections: [CandidateAuditFormattingRejection]
}

struct CandidateAuditFormattingRejection {
    let code: String
}

struct SourceGapFormattingSanitizer {
    func sanitize(
        proposed: String,
        expected: String,
        glossaryTerms: [String]
    ) -> CandidateAuditFormattingResult {
        CandidateAuditFormattingResult(text: expected, rejections: [])
    }
}
