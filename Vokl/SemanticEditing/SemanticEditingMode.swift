import Foundation

enum SemanticEditingMode: String, CaseIterable, Identifiable, Sendable {
    case general
    case prompt
    case creativeProse

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .general:
            return "General"
        case .prompt:
            return "Prompt"
        case .creativeProse:
            return "Creative Prose"
        }
    }

    var shortDisplayName: String {
        switch self {
        case .general:
            return "General"
        case .prompt:
            return "Prompt"
        case .creativeProse:
            return "Prose"
        }
    }

    var description: String {
        switch self {
        case .general:
            return "Cleans up corrections, repetition, paragraphs, and explicit lists."
        case .prompt:
            return "Preserves every requirement and constraint while making dictated prompts clearer."
        case .creativeProse:
            return "Lightly copy-edits while preserving voice, dialogue, rhythm, and intentional repetition."
        }
    }

    static func storedValue(_ rawValue: String?) -> SemanticEditingMode {
        rawValue.flatMap(Self.init(rawValue:)) ?? .general
    }

    func supportsSpecializedEditing(locale: Locale) -> Bool {
        guard self != .general else { return true }
        return locale.language.languageCode?.identifier.lowercased() == "en"
    }
}

struct SemanticEditingPolicy: Sendable, Equatable {
    let mode: SemanticEditingMode
    let removeFillerWords: Bool
    let maximumChangedTokenFraction: Double
    let minimumOrderedCoverage: Double
    let maximumRawExpansion: Double
    let protectsQuotedTextExactly: Bool
    let protectsPerspective: Bool

    static func policy(
        for mode: SemanticEditingMode,
        removeFillerWords: Bool
    ) -> SemanticEditingPolicy {
        switch mode {
        case .general:
            return SemanticEditingPolicy(
                mode: mode,
                removeFillerWords: removeFillerWords,
                maximumChangedTokenFraction: 0.30,
                minimumOrderedCoverage: 0.70,
                maximumRawExpansion: 1.60,
                protectsQuotedTextExactly: true,
                protectsPerspective: false
            )
        case .prompt:
            return SemanticEditingPolicy(
                mode: mode,
                removeFillerWords: removeFillerWords,
                maximumChangedTokenFraction: 0.20,
                minimumOrderedCoverage: 0.80,
                maximumRawExpansion: 1.35,
                protectsQuotedTextExactly: true,
                protectsPerspective: false
            )
        case .creativeProse:
            return SemanticEditingPolicy(
                mode: mode,
                removeFillerWords: removeFillerWords,
                maximumChangedTokenFraction: 0.12,
                minimumOrderedCoverage: 0.90,
                maximumRawExpansion: 1.20,
                protectsQuotedTextExactly: false,
                protectsPerspective: true
            )
        }
    }
}

struct SemanticEditingSessionOverride: Sendable, Equatable {
    let mode: SemanticEditingMode
    let enabled: Bool

    init(mode: SemanticEditingMode, enabled: Bool = true) {
        self.mode = mode
        self.enabled = enabled
    }
}

enum SemanticEditingScope: Sendable, Equatable {
    case wholeDocument
    case chunk(index: Int, count: Int)
}
