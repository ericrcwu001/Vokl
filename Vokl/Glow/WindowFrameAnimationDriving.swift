import AppKit
import QuartzCore

@MainActor
protocol WindowFrameAnimationDriving {
    func run(
        duration: TimeInterval,
        timingFunction: CAMediaTimingFunctionName,
        animations: @escaping () -> Void,
        completion: (@Sendable () -> Void)?
    )
}

@MainActor
struct WindowFrameNSAnimationDriver: WindowFrameAnimationDriving {
    func run(
        duration: TimeInterval,
        timingFunction: CAMediaTimingFunctionName,
        animations: @escaping () -> Void,
        completion: (@Sendable () -> Void)?
    ) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: timingFunction)
            context.allowsImplicitAnimation = true
            animations()
        }, completionHandler: completion)
    }
}
