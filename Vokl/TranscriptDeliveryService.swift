import AppKit
import Foundation

struct TranscriptDeliveryPreferences: Sendable, Equatable {
    let autoCopyToClipboard: Bool
    let autoPasteTranscription: Bool
    let addSpaceAfterSentence: Bool

    static func current() -> TranscriptDeliveryPreferences {
        let preferences = AppPreferences.shared
        return TranscriptDeliveryPreferences(
            autoCopyToClipboard: preferences.autoCopyToClipboard,
            autoPasteTranscription: preferences.autoPasteTranscription,
            addSpaceAfterSentence: preferences.addSpaceAfterSentence
        )
    }
}

/// Identifies the exact application instance that owned focus when recording
/// started. A PID alone is insufficient because macOS can reuse it after an
/// application relaunch.
struct TranscriptDeliveryTargetIdentity: Sendable, Equatable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let launchDate: Date?
}

struct TranscriptDeliveryContext: Sendable, Equatable {
    let preferences: TranscriptDeliveryPreferences
    let target: TranscriptDeliveryTargetIdentity?

    init(
        preferences: TranscriptDeliveryPreferences,
        target: TranscriptDeliveryTargetIdentity?
    ) {
        self.preferences = preferences
        self.target = target
    }

    /// Compatibility initializer for callers that cannot resolve application
    /// metadata. Such a context is intentionally not considered paste-safe.
    init(
        preferences: TranscriptDeliveryPreferences,
        targetProcessIdentifier: pid_t?
    ) {
        self.preferences = preferences
        self.target = targetProcessIdentifier.map {
            TranscriptDeliveryTargetIdentity(
                processIdentifier: $0,
                bundleIdentifier: nil,
                launchDate: nil
            )
        }
    }
}

enum TranscriptDeliveryResult: Sendable, Equatable {
    case noAction
    case copied
    case pasted
    case copiedBecauseTargetChanged
}

@MainActor
struct TranscriptDeliveryService {
    static let targetChangedNotification = Notification.Name(
        "TranscriptDeliveryService.targetChanged"
    )

    private let frontmostTargetIdentity: () -> TranscriptDeliveryTargetIdentity?
    private let copyToClipboard: (String) -> Void
    private let pasteAndKeepInClipboard: (String) -> Void
    private let pasteAndRestoreClipboard: (String) -> Void
    private let notifyTargetChanged: @MainActor () -> Void

    init(
        frontmostTargetIdentity: @escaping () -> TranscriptDeliveryTargetIdentity? = {
            guard let application = NSWorkspace.shared.frontmostApplication else {
                return nil
            }
            return TranscriptDeliveryTargetIdentity(
                processIdentifier: application.processIdentifier,
                bundleIdentifier: application.bundleIdentifier,
                launchDate: application.launchDate
            )
        },
        copyToClipboard: @escaping (String) -> Void = ClipboardUtil.copyToClipboard,
        pasteAndKeepInClipboard: @escaping (String) -> Void =
            ClipboardUtil.insertTextAndKeepInClipboard,
        pasteAndRestoreClipboard: @escaping (String) -> Void = ClipboardUtil.insertText,
        notifyTargetChanged: @escaping @MainActor () -> Void = Self.postTargetChangedNotification
    ) {
        self.frontmostTargetIdentity = frontmostTargetIdentity
        self.copyToClipboard = copyToClipboard
        self.pasteAndKeepInClipboard = pasteAndKeepInClipboard
        self.pasteAndRestoreClipboard = pasteAndRestoreClipboard
        self.notifyTargetChanged = notifyTargetChanged
    }

    func captureContext() -> TranscriptDeliveryContext {
        TranscriptDeliveryContext(
            preferences: .current(),
            target: frontmostTargetIdentity()
        )
    }

    @discardableResult
    func deliver(
        _ text: String,
        context: TranscriptDeliveryContext
    ) -> TranscriptDeliveryResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .noAction }

        let preferences = context.preferences
        let finalText = Self.applyPostProcessing(
            text,
            addSpaceAfterSentence: preferences.addSpaceAfterSentence
        )

        if preferences.autoPasteTranscription {
            guard let target = context.target,
                  Self.isPasteSafe(target: target, current: frontmostTargetIdentity()) else {
                copyToClipboard(finalText)
                notifyTargetChanged()
                return .copiedBecauseTargetChanged
            }

            if preferences.autoCopyToClipboard {
                pasteAndKeepInClipboard(finalText)
            } else {
                pasteAndRestoreClipboard(finalText)
            }
            return .pasted
        }

        if preferences.autoCopyToClipboard {
            copyToClipboard(finalText)
            return .copied
        }
        return .noAction
    }

    /// Paste requires all three captured identity components. Missing launch
    /// metadata is treated as unsafe instead of falling back to PID equality.
    static func isPasteSafe(
        target: TranscriptDeliveryTargetIdentity,
        current: TranscriptDeliveryTargetIdentity?
    ) -> Bool {
        guard let current,
              let targetBundle = target.bundleIdentifier,
              let currentBundle = current.bundleIdentifier,
              let targetLaunchDate = target.launchDate,
              let currentLaunchDate = current.launchDate else {
            return false
        }
        return target.processIdentifier == current.processIdentifier
            && targetBundle == currentBundle
            && targetLaunchDate == currentLaunchDate
    }

    /// Convenience for manual delivery actions that intentionally target the
    /// application focused at the moment the action is invoked.
    @discardableResult
    func deliver(_ text: String) -> TranscriptDeliveryResult {
        deliver(text, context: captureContext())
    }

    static func applyPostProcessing(_ text: String) -> String {
        applyPostProcessing(
            text,
            addSpaceAfterSentence: AppPreferences.shared.addSpaceAfterSentence
        )
    }

    static func applyPostProcessing(
        _ text: String,
        addSpaceAfterSentence: Bool
    ) -> String {
        guard addSpaceAfterSentence,
              let lastCharacter = text.last,
              lastCharacter.isPunctuation else {
            return text
        }
        return text + " "
    }

    private static func postTargetChangedNotification() {
        NotificationCenter.default.post(name: targetChangedNotification, object: nil)

        let notification = NSUserNotification()
        notification.title = "Transcript copied"
        notification.informativeText = "The original app is no longer focused, so the transcript was copied instead of pasted."
        NSUserNotificationCenter.default.deliver(notification)
    }
}
