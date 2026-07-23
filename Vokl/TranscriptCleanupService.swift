import Foundation

/// Protected-span-aware deterministic hesitation cleanup. Every edit remains
/// anchored to the immutable source, so deleting a filler cannot normalize an
/// unrelated line ending, indentation run, URL, quotation, unit, or code gap.
struct TranscriptCleanupService: Sendable {
    static let shared = TranscriptCleanupService()

    func clean(_ transcript: String, languageCode: String) -> String {
        guard isEnglish(languageCode), !transcript.isEmpty else { return transcript }
        let locale = Locale(identifier: languageCode)
        let snapshot = TranscriptSnapshot(transcript)
        let operations = SourceFirstEditAnalyzer().mandatoryHesitations(
            in: snapshot,
            mode: .general,
            locale: locale,
            enabled: true
        )
        return SourceEditLedger(snapshot: snapshot)
            .applyValidated(operations).text
    }

    private func isEnglish(_ languageCode: String) -> Bool {
        let normalized = languageCode
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        return normalized == "en" || normalized.hasPrefix("en-")
    }
}
