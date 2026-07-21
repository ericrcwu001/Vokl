import AppKit
import ApplicationServices
import Carbon
import Cocoa
import Foundation
import KeyboardShortcuts
import SwiftUI

extension KeyboardShortcuts.Name {
    static let toggleRecord = Self("toggleRecord", default: .init(.backtick, modifiers: .option))
    static let recordGeneral = Self("recordGeneral")
    static let recordPrompt = Self("recordPrompt")
    static let recordCreativeProse = Self("recordCreativeProse")
    static let escape = Self("escape", default: .init(.escape))
}

enum DictationShortcutTrigger: Equatable {
    case selectedProfile
    case general
    case prompt
    case creativeProse

    var semanticEditingOverride: SemanticEditingSessionOverride? {
        switch self {
        case .selectedProfile: return nil
        case .general: return SemanticEditingSessionOverride(mode: .general)
        case .prompt: return SemanticEditingSessionOverride(mode: .prompt)
        case .creativeProse: return SemanticEditingSessionOverride(mode: .creativeProse)
        }
    }
}

class ShortcutManager {
    static let shared = ShortcutManager()

    private var activeVm: IndicatorViewModel?
    private var activeTrigger: DictationShortcutTrigger?
    private var holdWorkItem: DispatchWorkItem?
    private let holdThreshold: TimeInterval = 0.3
    private var holdMode = false
    private var useModifierOnlyHotkey = false

    private init() {
        setupKeyboardShortcuts()
        setupModifierKeyMonitor()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotkeySettingsChanged),
            name: .hotkeySettingsChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(indicatorWindowDidHide),
            name: .indicatorWindowDidHide,
            object: nil
        )
    }

    @objc private func indicatorWindowDidHide() {
        activeVm = nil
        activeTrigger = nil
        holdMode = false
    }

    @objc private func hotkeySettingsChanged() {
        setupModifierKeyMonitor()
    }

    private func setupKeyboardShortcuts() {
        register(.toggleRecord, trigger: .selectedProfile)
        register(.recordGeneral, trigger: .general)
        register(.recordPrompt, trigger: .prompt)
        register(.recordCreativeProse, trigger: .creativeProse)

        KeyboardShortcuts.onKeyUp(for: .escape) { [weak self] in
            Task { @MainActor in
                guard self?.activeVm != nil else { return }
                IndicatorWindowManager.shared.stopForce()
                self?.activeVm = nil
                self?.activeTrigger = nil
            }
        }
        KeyboardShortcuts.disable(.escape)
    }

    private func register(
        _ name: KeyboardShortcuts.Name,
        trigger: DictationShortcutTrigger
    ) {
        KeyboardShortcuts.onKeyDown(for: name) { [weak self] in
            self?.handleKeyDown(trigger: trigger)
        }
        KeyboardShortcuts.onKeyUp(for: name) { [weak self] in
            self?.handleKeyUp(trigger: trigger)
        }
    }

    private func setupModifierKeyMonitor() {
        let modifierKeyString = AppPreferences.shared.modifierOnlyHotkey
        let modifierKey = ModifierKey(rawValue: modifierKeyString) ?? .none

        if modifierKey != .none {
            useModifierOnlyHotkey = true
            KeyboardShortcuts.disable(.toggleRecord)
            ModifierKeyMonitor.shared.onKeyDown = { [weak self] in
                self?.handleKeyDown(trigger: .selectedProfile)
            }
            ModifierKeyMonitor.shared.onKeyUp = { [weak self] in
                self?.handleKeyUp(trigger: .selectedProfile)
            }
            ModifierKeyMonitor.shared.start(modifierKey: modifierKey)
        } else {
            useModifierOnlyHotkey = false
            ModifierKeyMonitor.shared.stop()
            KeyboardShortcuts.enable(.toggleRecord)
        }
    }

    private func handleKeyDown(trigger: DictationShortcutTrigger) {
        holdWorkItem?.cancel()
        holdMode = false
        let holdToRecordEnabled = AppPreferences.shared.holdToRecord

        Task { @MainActor in
            if RecordingCoordinator.shared.isActive {
                RecordingCoordinator.shared.stop()
                self.activeVm = nil
                self.activeTrigger = nil
                return
            }

            guard self.activeVm == nil else {
                IndicatorWindowManager.shared.stopRecording()
                self.activeVm = nil
                self.activeTrigger = nil
                return
            }

            // Prefer the focused caret when it is available. Passing the mouse
            // position here made it indistinguishable from focus and could put
            // the recording UI on an unrelated display.
            let indicatorPoint = FocusUtils.getCaretRect().map {
                FocusUtils.convertAXPointToCocoa($0.origin)
            }
            let vm = IndicatorWindowManager.shared.show(nearPoint: indicatorPoint)
            vm.startRecording(semanticEditingOverride: trigger.semanticEditingOverride)
            self.activeVm = vm
            self.activeTrigger = trigger
        }

        if holdToRecordEnabled {
            let workItem = DispatchWorkItem { [weak self] in
                guard self?.activeTrigger == trigger else { return }
                self?.holdMode = true
            }
            holdWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + holdThreshold, execute: workItem)
        }
    }

    private func handleKeyUp(trigger: DictationShortcutTrigger) {
        guard activeTrigger == trigger else { return }
        holdWorkItem?.cancel()
        holdWorkItem = nil
        let holdToRecordEnabled = AppPreferences.shared.holdToRecord

        Task { @MainActor in
            guard holdToRecordEnabled, self.holdMode, self.activeTrigger == trigger else {
                return
            }
            IndicatorWindowManager.shared.stopRecording()
            self.activeVm = nil
            self.activeTrigger = nil
            self.holdMode = false
        }
    }
}
