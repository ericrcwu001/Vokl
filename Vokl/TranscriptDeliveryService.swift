import Foundation

@MainActor
struct TranscriptDeliveryService {
    func deliver(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let finalText = Self.applyPostProcessing(text)
        let prefs = AppPreferences.shared

        if prefs.autoPasteTranscription {
            if prefs.autoCopyToClipboard {
                ClipboardUtil.insertTextAndKeepInClipboard(finalText)
            } else {
                ClipboardUtil.insertText(finalText)
            }
        } else if prefs.autoCopyToClipboard {
            ClipboardUtil.copyToClipboard(finalText)
        }
    }

    static func applyPostProcessing(_ text: String) -> String {
        guard AppPreferences.shared.addSpaceAfterSentence,
              let lastCharacter = text.last,
              lastCharacter.isPunctuation else {
            return text
        }
        return text + " "
    }
}
