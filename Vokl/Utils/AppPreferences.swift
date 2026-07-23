import Foundation

@propertyWrapper
struct UserDefault<T> {
    let key: String
    let defaultValue: T
    
    var wrappedValue: T {
        get { UserDefaults.standard.object(forKey: key) as? T ?? defaultValue }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

@propertyWrapper
struct OptionalUserDefault<T> {
    let key: String
    
    var wrappedValue: T? {
        get { UserDefaults.standard.object(forKey: key) as? T }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

final class AppPreferences {
    static let shared = AppPreferences()
    private init() {
        migrateOldPreferences()
    }
    
    private func migrateOldPreferences() {
        if let oldPath = UserDefaults.standard.string(forKey: "selectedModelPath"),
           UserDefaults.standard.string(forKey: "selectedWhisperModelPath") == nil {
            UserDefaults.standard.set(oldPath, forKey: "selectedWhisperModelPath")
        }
    }
    
    // Engine settings
    @UserDefault(key: "selectedEngine", defaultValue: "whisper")
    var selectedEngine: String
    
    // Model settings
    var selectedModelPath: String? {
        get {
            if selectedEngine == "whisper" {
                return selectedWhisperModelPath
            }
            return nil
        }
        set {
            if selectedEngine == "whisper" {
                selectedWhisperModelPath = newValue
            }
        }
    }
    
    @OptionalUserDefault(key: "selectedWhisperModelPath")
    var selectedWhisperModelPath: String?
    
    @UserDefault(key: "fluidAudioModelVersion", defaultValue: "v3")
    var fluidAudioModelVersion: String
    
    @UserDefault(key: "whisperLanguage", defaultValue: "en")
    var whisperLanguage: String
    
    // Transcription settings
    @UserDefault(key: "translateToEnglish", defaultValue: false)
    var translateToEnglish: Bool
    
    @UserDefault(key: "suppressBlankAudio", defaultValue: true)
    var suppressBlankAudio: Bool
    
    @UserDefault(key: "showTimestamps", defaultValue: false)
    var showTimestamps: Bool
    
    @UserDefault(key: "temperature", defaultValue: 0.0)
    var temperature: Double
    
    @UserDefault(key: "noSpeechThreshold", defaultValue: 0.6)
    var noSpeechThreshold: Double
    
    @UserDefault(key: "initialPrompt", defaultValue: "")
    var initialPrompt: String
    
    @UserDefault(key: "useBeamSearch", defaultValue: false)
    var useBeamSearch: Bool
    
    @UserDefault(key: "beamSize", defaultValue: 5)
    var beamSize: Int
    
    @UserDefault(key: "debugMode", defaultValue: false)
    var debugMode: Bool
    
    @UserDefault(key: "playSoundOnRecordStart", defaultValue: false)
    var playSoundOnRecordStart: Bool
    
    @UserDefault(key: "hasCompletedOnboarding", defaultValue: false)
    var hasCompletedOnboarding: Bool
    
    @UserDefault(key: "useAsianAutocorrect", defaultValue: true)
    var useAsianAutocorrect: Bool
    
    @OptionalUserDefault(key: "selectedMicrophoneData")
    var selectedMicrophoneData: Data?
    
    @UserDefault(key: "modifierOnlyHotkey", defaultValue: "none")
    var modifierOnlyHotkey: String
    
    @UserDefault(key: "holdToRecord", defaultValue: true)
    var holdToRecord: Bool
    
    @UserDefault(key: "addSpaceAfterSentence", defaultValue: true)
    var addSpaceAfterSentence: Bool

    @UserDefault(key: "removeFillerWords", defaultValue: true)
    var removeFillerWords: Bool

    @UserDefault(key: "semanticEditingEnabled", defaultValue: false)
    private var semanticEditingEnabledStored: Bool

    var semanticEditingEnabled: Bool {
        get { semanticEditingEnabledStored }
        set {
            guard newValue != semanticEditingEnabledStored else { return }
            semanticEditingEnabledStored = newValue
            NotificationCenter.default.post(
                name: .semanticEditingPreferencesChanged,
                object: nil
            )
        }
    }

    @UserDefault(key: "semanticEditingMode", defaultValue: SemanticEditingMode.general.rawValue)
    private var semanticEditingModeRawValue: String

    var semanticEditingMode: SemanticEditingMode {
        get { SemanticEditingMode.storedValue(semanticEditingModeRawValue) }
        set {
            guard newValue != semanticEditingMode else { return }
            semanticEditingModeRawValue = newValue.rawValue
            NotificationCenter.default.post(
                name: .semanticEditingPreferencesChanged,
                object: nil
            )
        }
    }

    @UserDefault(key: "semanticEditingGlossary", defaultValue: "")
    var semanticEditingGlossary: String

    /// Hidden rollout/rollback flag. It is intentionally not exposed in the
    /// user-facing settings UI; internal builds can persist `prompt-v4-rewrite`
    /// to roll back or `prompt-v5-ops-shadow` for background shadow evaluation.
    @UserDefault(
        key: "internalSemanticEditingPipelineVersion",
        defaultValue: SemanticEditingPipelineSelection.productionDefault.rawValue
    )
    private var semanticEditingPipelineVersionRawValue: String

    var semanticEditingPipelineVersion: SemanticEditingPipelineSelection {
        get {
            SemanticEditingPipelineSelection.storedValue(
                semanticEditingPipelineVersionRawValue
            )
        }
        set { semanticEditingPipelineVersionRawValue = newValue.rawValue }
    }

    var semanticEditingLanguageCode: String? {
        if selectedEngine == "whisper" {
            if translateToEnglish { return "en" }
            return whisperLanguage == "auto" ? nil : whisperLanguage
        }
        if selectedEngine == "fluidaudio", fluidAudioModelVersion == "v2" {
            return "en"
        }
        return nil
    }

    // Clipboard settings
    @UserDefault(key: "autoCopyToClipboard", defaultValue: true)
    var autoCopyToClipboard: Bool

    @UserDefault(key: "autoPasteTranscription", defaultValue: true)
    var autoPasteTranscription: Bool
}
