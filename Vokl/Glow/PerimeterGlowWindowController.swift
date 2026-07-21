import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class PerimeterGlowWindowController {
    private let viewModel: PerimeterGlowViewModel
    private let showFadeDuration: TimeInterval
    private let hideFadeDuration: TimeInterval
    private let animationDriver: any WindowFrameAnimationDriving
    private lazy var window: NSWindow = makeWindow()
    private var animationToken: UInt64 = 0

    private(set) var orderOutCallCount = 0

    init(
        viewModel: PerimeterGlowViewModel? = nil,
        showFadeDuration: TimeInterval = 0.26,
        hideFadeDuration: TimeInterval = 0.5,
        animationDriver: (any WindowFrameAnimationDriving)? = nil
    ) {
        self.viewModel = viewModel ?? PerimeterGlowViewModel()
        self.showFadeDuration = showFadeDuration
        self.hideFadeDuration = hideFadeDuration
        self.animationDriver = animationDriver ?? WindowFrameNSAnimationDriver()
    }

    var isWindowVisibleForTesting: Bool {
        window.isVisible
    }

    var windowAlphaForTesting: CGFloat {
        window.alphaValue
    }

    func show(on screen: NSScreen) {
        positionWindow(on: screen)
        animationToken &+= 1

        if !window.isVisible {
            viewModel.beginVisibleIntroIfNeeded(now: Date())
            viewModel.animateVisible(duration: showFadeDuration)
            window.alphaValue = 0
            window.orderFrontRegardless()
        } else {
            viewModel.animateVisible(duration: showFadeDuration)
        }

        animationDriver.run(
            duration: showFadeDuration,
            timingFunction: .easeOut,
            animations: { [weak self] in
                guard let self else {
                    return
                }
                self.window.alphaValue = 1
            },
            completion: nil
        )
    }

    func reposition(on screen: NSScreen) {
        positionWindow(on: screen)
    }

    func updateVoiceActivity(level: Double) {
        viewModel.updateVoiceLevel(level, now: Date())
    }

    func hide() {
        animationToken &+= 1
        let currentToken = animationToken

        viewModel.animateHidden(duration: hideFadeDuration)
        guard window.isVisible else {
            viewModel.clearIntroState()
            viewModel.resetVoiceActivity()
            return
        }

        animationDriver.run(
            duration: hideFadeDuration,
            timingFunction: .easeOut,
            animations: { [weak self] in
                guard let self else {
                    return
                }
                self.window.alphaValue = 0
            },
            completion: { [weak self] in
                MainActor.assumeIsolated {
                    self?.completeHideAnimationIfCurrent(token: currentToken)
                }
            }
        )
    }

    private func completeHideAnimationIfCurrent(token: UInt64) {
        guard token == animationToken else {
            return
        }

        orderOutCallCount += 1
        window.orderOut(nil)
        viewModel.clearIntroState()
        viewModel.resetVoiceActivity()
    }

    private func positionWindow(on screen: NSScreen) {
        window.setFrame(screen.frame, display: true)
    }

    private func makeWindow() -> NSWindow {
        let hostingController = NSHostingController(rootView: PerimeterGlowView(viewModel: viewModel))
        // Use a non-activating NSPanel (not a plain NSWindow) so the overlay
        // reliably appears while the app runs as an .accessory (menu-bar) app
        // during global-hotkey dictation, without stealing keyboard focus.
        let panel = NSPanel(
            contentRect: .init(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.contentViewController = hostingController
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        // .statusBar (25) sits above the system menu bar (24), so the glow's
        // top edge isn't clipped by the menu bar. The indicator pill renders in
        // the transparent interior, so it stays visible despite the lower level.
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }
}

@MainActor
final class PerimeterGlowViewModel: ObservableObject {
    @Published private(set) var voiceLevel = 0.0
    @Published private(set) var visibilityProgress = 0.0
    @Published private(set) var introStartedAt: Date?

    private var highMotionHoldUntil: Date?

    func updateVoiceLevel(_ level: Double, now: Date = Date()) {
        let clamped = max(0, min(level, 1))

        if clamped >= PerimeterGlowStyle.highMotionVoiceThreshold {
            touchHighMotion(until: now.addingTimeInterval(PerimeterGlowStyle.highMotionDecayWindow))
        }

        let crossedHighMotionThreshold =
            (voiceLevel < PerimeterGlowStyle.highMotionVoiceThreshold && clamped >= PerimeterGlowStyle.highMotionVoiceThreshold) ||
            (voiceLevel >= PerimeterGlowStyle.highMotionVoiceThreshold && clamped < PerimeterGlowStyle.highMotionVoiceThreshold)
        let crossedPauseThreshold =
            (voiceLevel <= PerimeterGlowStyle.pauseVoiceThreshold && clamped > PerimeterGlowStyle.pauseVoiceThreshold) ||
            (voiceLevel > PerimeterGlowStyle.pauseVoiceThreshold && clamped <= PerimeterGlowStyle.pauseVoiceThreshold)

        if !crossedHighMotionThreshold,
           !crossedPauseThreshold,
           abs(clamped - voiceLevel) < PerimeterGlowStyle.voiceQuantizationStep {
            return
        }

        voiceLevel = clamped
    }

    func beginVisibleIntroIfNeeded(now: Date = Date()) {
        if introStartedAt == nil {
            introStartedAt = now
        }
        touchHighMotion(until: now.addingTimeInterval(PerimeterGlowStyle.introDuration))
    }

    func animateVisible(duration: TimeInterval = 0.26) {
        withAnimation(.easeOut(duration: duration)) {
            visibilityProgress = 1
        }
    }

    func animateHidden(duration: TimeInterval = 0.5) {
        withAnimation(.easeOut(duration: duration)) {
            visibilityProgress = 0
        }
    }

    func clearIntroState() {
        introStartedAt = nil
        highMotionHoldUntil = nil
    }

    func resetVoiceActivity() {
        voiceLevel = 0
    }

    func renderMode(now: Date = Date()) -> PerimeterGlowRenderMode {
        PerimeterGlowStyle.renderMode(
            visibilityProgress: visibilityProgress,
            voiceLevel: voiceLevel,
            introActive: PerimeterGlowStyle.isIntroActive(startedAt: introStartedAt, now: now),
            highMotionHoldUntil: highMotionHoldUntil,
            now: now
        )
    }

    private func touchHighMotion(until: Date) {
        if let highMotionHoldUntil, highMotionHoldUntil > until {
            return
        }
        highMotionHoldUntil = until
    }
}
