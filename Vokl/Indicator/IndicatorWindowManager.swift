import AppKit
import KeyboardShortcuts
import SwiftUI

struct IndicatorWindowLayout {
    static func frame(
        in visibleFrame: NSRect,
        windowSize: NSSize,
        bottomMargin: CGFloat = 24
    ) -> NSRect {
        let width = min(windowSize.width, visibleFrame.width)
        let height = min(windowSize.height, visibleFrame.height)
        let x = visibleFrame.midX - width / 2
        let unclampedY = visibleFrame.minY + bottomMargin
        let y = min(unclampedY, visibleFrame.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

@MainActor
class IndicatorWindowManager: IndicatorViewDelegate {
    static let shared = IndicatorWindowManager()

    var window: NSWindow?
    var viewModel: IndicatorViewModel?

    private let glow = PerimeterGlowWindowController()
    private var glowLevelTimer: Timer?
    private var targetDisplayID: CGDirectDisplayID?
    private var screenParametersObserver: Any?

    private init() {
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.repositionWindow()
            }
        }
    }

    func show(nearPoint point: NSPoint? = nil) -> IndicatorViewModel {

        KeyboardShortcuts.enable(.escape)

        // Create new view model
        let newViewModel = IndicatorViewModel()
        newViewModel.delegate = self
        viewModel = newViewModel

        if window == nil {
            // Create window if it doesn't exist - using NSPanel for full-screen compatibility
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 60),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )

            panel.isFloatingPanel = true
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            self.window = panel
        }

        // Select a display once for this recording session. A focused caret is
        // the most precise signal; otherwise use the frontmost app's focused
        // window before falling back to the pointer.
        let targetScreen = point.flatMap { FocusUtils.screenContaining(point: $0) }
            ?? FocusUtils.getFocusedWindowScreen()
            ?? FocusUtils.screenContaining(point: NSEvent.mouseLocation)
            ?? NSScreen.main
        targetDisplayID = targetScreen.flatMap(Self.displayID(for:))
        if let window = window, let screen = targetScreen {
            window.setFrame(
                IndicatorWindowLayout.frame(
                    in: screen.visibleFrame,
                    windowSize: window.frame.size
                ),
                display: true
            )

            // Set content view
            let hostingView = NSHostingView(rootView: IndicatorWindow(viewModel: newViewModel))
            window.contentView = hostingView
        }

        if let screen = targetScreen {
            glow.show(on: screen)
        }
        startGlowLevelTimer()

        window?.orderFront(nil)
        return newViewModel
    }

    func stopRecording() {
        viewModel?.startDecoding()
    }

    func stopForce() {
        viewModel?.cancelRecording()
        viewModel?.cleanup()
        hide()
    }

    func hide() {
        KeyboardShortcuts.disable(.escape)

        stopGlowLevelTimer()
        glow.hide()

        Task {
            guard let viewModel = self.viewModel else { return }

            await viewModel.hideWithAnimation()
            viewModel.cleanup()

            self.window?.contentView = nil
            self.window?.orderOut(nil)
            self.viewModel = nil
            self.targetDisplayID = nil

            NotificationCenter.default.post(name: .indicatorWindowDidHide, object: nil)
        }
    }

    func didFinishDecoding() {
        hide()
    }

    private func startGlowLevelTimer() {
        stopGlowLevelTimer()
        glowLevelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.glow.updateVoiceActivity(level: AudioRecorder.shared.currentInputLevel())
            }
        }
    }

    private func stopGlowLevelTimer() {
        glowLevelTimer?.invalidate()
        glowLevelTimer = nil
    }

    private func repositionWindow() {
        guard let window, window.isVisible else { return }
        let screen = targetDisplayID.flatMap { displayID in
            NSScreen.screens.first { Self.displayID(for: $0) == displayID }
        } ?? NSScreen.main
        guard let screen else { return }

        targetDisplayID = Self.displayID(for: screen)
        window.setFrame(
            IndicatorWindowLayout.frame(
                in: screen.visibleFrame,
                windowSize: window.frame.size
            ),
            display: true
        )
        glow.reposition(on: screen)
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }
}
