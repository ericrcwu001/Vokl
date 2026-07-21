import SwiftUI

struct PerimeterGlowPaletteStop: Equatable {
    let location: Double
    let red: Double
    let green: Double
    let blue: Double

    var gradientStop: Gradient.Stop {
        .init(color: Color(red: red, green: green, blue: blue), location: location)
    }
}

enum PerimeterGlowRenderMode: Equatable {
    case paused
    case lowMotion
    case highMotion

    var minimumInterval: TimeInterval {
        switch self {
        case .paused:
            return 1.0 / 45.0
        case .lowMotion:
            return 1.0 / 45.0
        case .highMotion:
            return 1.0 / 60.0
        }
    }

    var isPaused: Bool {
        self == .paused
    }
}

enum PerimeterGlowStyle {
    static let referencePaletteStops: [PerimeterGlowPaletteStop] = [
        .init(location: 0.00, red: 1.000, green: 0.694, blue: 0.000),
        .init(location: 0.18, red: 1.000, green: 0.588, blue: 0.220),
        .init(location: 0.40, red: 1.000, green: 0.427, blue: 0.545),
        .init(location: 0.62, red: 0.973, green: 0.333, blue: 0.722),
        .init(location: 0.80, red: 0.608, green: 0.502, blue: 1.000),
        .init(location: 0.92, red: 0.188, green: 0.788, blue: 1.000),
        .init(location: 1.00, red: 0.745, green: 0.922, blue: 1.000)
    ]
    static let referenceGradient = Gradient(stops: referencePaletteStops.map(\.gradientStop))
    static let accentGradient = Gradient(stops: referencePaletteStops.map { stop in
        let opacity = stop.location < 0.70 ? 0.70 : 0.56
        return .init(
            color: Color(red: stop.red, green: stop.green, blue: stop.blue, opacity: opacity),
            location: stop.location
        )
    })
    static let introClockwiseGradient = Gradient(stops: [
        .init(color: .clear, location: 0.00),
        .init(color: .clear, location: 0.74),
        .init(color: Color(red: 1.0, green: 0.67, blue: 0.20, opacity: 0.45), location: 0.88),
        .init(color: Color(red: 0.98, green: 0.37, blue: 0.69, opacity: 0.96), location: 0.97),
        .init(color: .clear, location: 1.00)
    ])
    static let introCounterClockwiseGradient = Gradient(stops: [
        .init(color: .clear, location: 0.00),
        .init(color: .clear, location: 0.74),
        .init(color: Color(red: 0.28, green: 0.76, blue: 1.0, opacity: 0.40), location: 0.88),
        .init(color: Color(red: 0.56, green: 0.50, blue: 1.0, opacity: 0.92), location: 0.97),
        .init(color: .clear, location: 1.00)
    ])
    static let introWarmVeilGradient = Gradient(stops: [
        .init(color: Color(red: 1.00, green: 0.72, blue: 0.25, opacity: 0.90), location: 0.00),
        .init(color: Color(red: 0.98, green: 0.37, blue: 0.69, opacity: 0.62), location: 0.34),
        .init(color: Color(red: 0.72, green: 0.44, blue: 1.00, opacity: 0.26), location: 0.66),
        .init(color: .clear, location: 1.00)
    ])
    static let introCoolVeilGradient = Gradient(stops: [
        .init(color: Color(red: 0.22, green: 0.82, blue: 1.00, opacity: 0.88), location: 0.00),
        .init(color: Color(red: 0.50, green: 0.56, blue: 1.00, opacity: 0.58), location: 0.36),
        .init(color: Color(red: 1.00, green: 0.50, blue: 0.74, opacity: 0.24), location: 0.70),
        .init(color: .clear, location: 1.00)
    ])
    static let highMotionVoiceThreshold = 0.22
    static let pauseVoiceThreshold = 0.015
    static let highMotionDecayWindow: TimeInterval = 0.45
    static let introDuration: TimeInterval = 1.25
    static let bottomCenterStartAngle = 90.0
    static let voiceQuantizationStep = 0.008
    static let quietVoiceGate = 0.16
    static let perimeterStrokeInset: CGFloat = 0

    static func clampedVoiceLevel(_ voiceLevel: Double) -> Double {
        let clamped = max(0, min(voiceLevel, 1))
        guard clamped >= quietVoiceGate else {
            return 0
        }
        let normalized = (clamped - quietVoiceGate) / (1 - quietVoiceGate)
        return max(0, min(pow(normalized, 0.52) * 1.32, 1))
    }

    static func clampedVisibilityProgress(_ visibilityProgress: Double) -> Double {
        max(0, min(visibilityProgress, 1))
    }

    static func effectiveVoiceLevel(voiceLevel: Double, visibilityProgress: Double) -> Double {
        let clampedVoice = clampedVoiceLevel(voiceLevel)
        let clampedVisibility = clampedVisibilityProgress(visibilityProgress)
        return max(0, min(clampedVoice * (0.45 + (0.55 * clampedVisibility)), 1))
    }

    static func introProgress(startedAt: Date?, now: Date) -> Double {
        guard let startedAt else {
            return 1
        }
        return max(0, min(now.timeIntervalSince(startedAt) / introDuration, 1))
    }

    static func introEnvelope(progress: Double) -> Double {
        let clamped = max(0, min(progress, 1))
        return sin(.pi * clamped)
    }

    static func introSpreadProgress(progress: Double) -> Double {
        let clamped = max(0, min(progress, 1))
        if clamped >= 0.62 {
            return 1
        }
        let phase = clamped / 0.62
        return 1 - pow(1 - phase, 3)
    }

    static func introSettleProgress(progress: Double) -> Double {
        let clamped = max(0, min(progress, 1))
        if clamped <= 0.62 {
            return 0
        }
        let phase = (clamped - 0.62) / 0.38
        return 0.5 - (0.5 * cos(.pi * phase))
    }

    static func introVeilStrength(progress: Double) -> Double {
        let clamped = max(0, min(progress, 1))
        let spread = introSpreadProgress(progress: clamped)
        let settle = introSettleProgress(progress: clamped)
        let tailFade = clamped > 0.84 ? max(0, min((1 - clamped) / 0.16, 1)) : 1
        return max(0, min(spread * (1 - pow(settle, 0.65)) * tailFade, 1))
    }

    static func introVeilRadiusMultiplier(progress: Double) -> Double {
        let spread = introSpreadProgress(progress: progress)
        let settle = introSettleProgress(progress: progress)
        return max(0.18, 0.22 + (1.28 * spread) - (0.40 * settle))
    }

    static func travelSpeedMultiplier(voiceLevel: Double) -> Double {
        1.0 + (0.9 * max(0, min(voiceLevel, 1)))
    }

    static func introClockwiseAngle(progress: Double) -> Double {
        bottomCenterStartAngle + (360 * max(0, min(progress, 1)))
    }

    static func introCounterClockwiseAngle(progress: Double) -> Double {
        bottomCenterStartAngle - (360 * max(0, min(progress, 1)))
    }

    static func perimeterRect(size: CGSize, perimeterInset: CGFloat) -> CGRect {
        let rect = CGRect(origin: .zero, size: size)
        let inset = max(perimeterInset, 0)
        return rect.insetBy(dx: inset, dy: inset)
    }

    static func introRevealProgress(introProgress: Double) -> Double {
        introSpreadProgress(progress: max(0, min(introProgress, 1)))
    }

    static func introRevealCenter(size: CGSize, perimeterInset: CGFloat) -> CGPoint {
        let rect = perimeterRect(size: size, perimeterInset: perimeterInset)
        return CGPoint(x: rect.midX, y: rect.maxY)
    }

    static func introRevealFullCoverageRadius(size: CGSize, perimeterInset: CGFloat) -> CGFloat {
        let rect = perimeterRect(size: size, perimeterInset: perimeterInset)
        guard rect.width > 0, rect.height > 0 else {
            return 0
        }

        let center = introRevealCenter(size: size, perimeterInset: perimeterInset)
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY)
        ]
        return corners.reduce(0) { currentMax, corner in
            max(currentMax, hypot(corner.x - center.x, corner.y - center.y))
        }
    }

    static func introRevealRadius(size: CGSize, perimeterInset: CGFloat, revealProgress: Double) -> CGFloat {
        let clampedRevealProgress = max(0, min(revealProgress, 1))
        let fullCoverageRadius = introRevealFullCoverageRadius(size: size, perimeterInset: perimeterInset)
        return fullCoverageRadius * CGFloat(clampedRevealProgress)
    }

    static func introRevealRadius(size: CGSize, perimeterInset: CGFloat, introProgress: Double) -> CGFloat {
        introRevealRadius(
            size: size,
            perimeterInset: perimeterInset,
            revealProgress: introRevealProgress(introProgress: introProgress)
        )
    }

    static func introRevealActive(introProgress: Double) -> Bool {
        introRevealProgress(introProgress: introProgress) < 1
    }

    static func introRevealMaskPath(size: CGSize, perimeterInset: CGFloat, introProgress: Double) -> Path {
        let revealCenter = introRevealCenter(size: size, perimeterInset: perimeterInset)
        let revealRadius = introRevealRadius(
            size: size,
            perimeterInset: perimeterInset,
            introProgress: introProgress
        )
        guard revealRadius.isFinite, revealRadius > 0 else {
            return Path()
        }
        return Path(
            ellipseIn: CGRect(
                x: revealCenter.x - revealRadius,
                y: revealCenter.y - revealRadius,
                width: revealRadius * 2,
                height: revealRadius * 2
            )
        )
    }

    static func isIntroActive(startedAt: Date?, now: Date) -> Bool {
        introProgress(startedAt: startedAt, now: now) < 1
    }

    static func renderMode(
        visibilityProgress: Double,
        voiceLevel: Double,
        introActive: Bool,
        highMotionHoldUntil: Date?,
        now: Date
    ) -> PerimeterGlowRenderMode {
        if clampedVisibilityProgress(visibilityProgress) <= 0.001,
           !introActive,
           voiceLevel <= pauseVoiceThreshold {
            return .paused
        }

        if introActive {
            return .highMotion
        }

        if voiceLevel >= highMotionVoiceThreshold {
            return .highMotion
        }

        if let highMotionHoldUntil, now < highMotionHoldUntil {
            return .highMotion
        }

        return .lowMotion
    }
}

struct PerimeterGlowFrameSnapshot: Equatable {
    let visibilityProgress: Double
    let voiceLevel: Double
    let breathLevel: Double
    let travelAngle: Double
    let introProgress: Double
    let introEnvelope: Double
    let introActive: Bool
    let clockwiseIntroAngle: Double
    let counterClockwiseIntroAngle: Double
    let introVeilStrength: Double
    let introVeilRadiusMultiplier: Double
    let widthScale: Double
    let opacityScale: Double
    let showChromaLayer: Bool

    let outerLineWidth: CGFloat
    let middleLineWidth: CGFloat
    let chromaLineWidth: CGFloat
    let introLineWidth: CGFloat
    let edgeHighlightLineWidth: CGFloat

    let outerBlurRadius: CGFloat
    let middleBlurRadius: CGFloat
    let chromaBlurRadius: CGFloat
    let introBlurRadius: CGFloat
    let edgeHighlightBlurRadius: CGFloat

    let outerOpacity: Double
    let middleOpacity: Double
    let chromaOpacity: Double
    let introOpacity: Double
    let edgeHighlightOpacity: Double

    init?(
        date: Date,
        visibilityProgress sourceVisibilityProgress: Double,
        voiceLevel sourceVoiceLevel: Double,
        introStartedAt: Date?,
        renderMode: PerimeterGlowRenderMode
    ) {
        guard sourceVisibilityProgress.isFinite, sourceVoiceLevel.isFinite else {
            assertionFailure("Perimeter glow snapshot received non-finite source values")
            return nil
        }

        let clampedVisibility = PerimeterGlowStyle.clampedVisibilityProgress(sourceVisibilityProgress)
        let effectiveVoiceLevel = PerimeterGlowStyle.effectiveVoiceLevel(
            voiceLevel: sourceVoiceLevel,
            visibilityProgress: clampedVisibility
        )
        let travelSpeed = PerimeterGlowStyle.travelSpeedMultiplier(voiceLevel: effectiveVoiceLevel)
        let travelPeriod = max(9.5 / max(travelSpeed, 0.0001), 0.0001)
        let travelPhase = date.timeIntervalSinceReferenceDate / travelPeriod
        let breathPhase = date.timeIntervalSinceReferenceDate / 3.8

        let breathLevel = 0.5 + (0.5 * sin(.pi * 2 * breathPhase))
        let introProgress = PerimeterGlowStyle.introProgress(startedAt: introStartedAt, now: date)
        let introEnvelope = PerimeterGlowStyle.introEnvelope(progress: introProgress)
        let introActive = introProgress < 1

        let widthScale = 0.35 + (0.65 * clampedVisibility)
        let opacityScale = clampedVisibility

        let outerLineWidth = CGFloat((12.8 + (8.8 * effectiveVoiceLevel)) * widthScale)
        let middleLineWidth = CGFloat((9.6 + (6.5 * effectiveVoiceLevel)) * widthScale)
        let chromaLineWidth = CGFloat((6.1 + (4.0 * effectiveVoiceLevel)) * widthScale)
        let introLineWidth = CGFloat((4.8 + (7.0 * introEnvelope)) * widthScale)
        let edgeHighlightLineWidth = CGFloat(0.92 * widthScale)

        let outerBlurRadius = CGFloat(16 + (12 * effectiveVoiceLevel))
        let middleBlurRadius = CGFloat(9.4 + (7.2 * effectiveVoiceLevel))
        let chromaBlurRadius = CGFloat(2.8 + (2.6 * effectiveVoiceLevel))
        let introBlurRadius = CGFloat(min(3.1 + (3.5 * introEnvelope), 6.4))
        let edgeHighlightBlurRadius = CGFloat(1.6)

        let outerOpacity = min((0.58 + (0.06 * breathLevel) + (0.30 * effectiveVoiceLevel)) * opacityScale, 0.94)
        let middleOpacity = min((0.46 + (0.05 * breathLevel) + (0.26 * effectiveVoiceLevel)) * opacityScale, 0.86)
        let chromaOpacity = min((0.70 + (0.04 * breathLevel) + (0.24 * effectiveVoiceLevel)) * opacityScale, 0.96)
        let introOpacity = min((0.15 + (0.24 * introEnvelope)) * opacityScale, 0.42)
        let edgeHighlightOpacity = min((0.05 + (0.012 * breathLevel) + (0.03 * effectiveVoiceLevel)) * opacityScale, 0.12)

        let finiteDoubleScalars: [Double] = [
            clampedVisibility,
            effectiveVoiceLevel,
            breathLevel,
            travelPhase,
            introProgress,
            introEnvelope,
            widthScale,
            opacityScale,
            outerOpacity,
            middleOpacity,
            chromaOpacity,
            introOpacity,
            edgeHighlightOpacity
        ]

        let finiteCGFloatScalars: [CGFloat] = [
            outerLineWidth,
            middleLineWidth,
            chromaLineWidth,
            introLineWidth,
            edgeHighlightLineWidth,
            outerBlurRadius,
            middleBlurRadius,
            chromaBlurRadius,
            introBlurRadius,
            edgeHighlightBlurRadius
        ]

        let nonNegativeCGFloatScalars: [CGFloat] = [
            outerLineWidth,
            middleLineWidth,
            chromaLineWidth,
            introLineWidth,
            edgeHighlightLineWidth,
            outerBlurRadius,
            middleBlurRadius,
            chromaBlurRadius,
            introBlurRadius,
            edgeHighlightBlurRadius
        ]

        guard finiteDoubleScalars.allSatisfy(\.isFinite),
              finiteCGFloatScalars.allSatisfy(\.isFinite),
              nonNegativeCGFloatScalars.allSatisfy({ $0 >= 0 }) else {
            assertionFailure("Perimeter glow snapshot produced invalid render values")
            return nil
        }

        self.visibilityProgress = clampedVisibility
        self.voiceLevel = effectiveVoiceLevel
        self.breathLevel = breathLevel
        self.travelAngle = (travelPhase * 270) + 32
        self.introProgress = introProgress
        self.introEnvelope = introEnvelope
        self.introActive = introActive
        self.clockwiseIntroAngle = PerimeterGlowStyle.introClockwiseAngle(progress: introProgress)
        self.counterClockwiseIntroAngle = PerimeterGlowStyle.introCounterClockwiseAngle(progress: introProgress)
        self.introVeilStrength = PerimeterGlowStyle.introVeilStrength(progress: introProgress)
        self.introVeilRadiusMultiplier = PerimeterGlowStyle.introVeilRadiusMultiplier(progress: introProgress)
        self.widthScale = widthScale
        self.opacityScale = opacityScale
        self.showChromaLayer = renderMode == .highMotion || introActive

        self.outerLineWidth = outerLineWidth
        self.middleLineWidth = middleLineWidth
        self.chromaLineWidth = chromaLineWidth
        self.introLineWidth = introLineWidth
        self.edgeHighlightLineWidth = edgeHighlightLineWidth

        self.outerBlurRadius = outerBlurRadius
        self.middleBlurRadius = middleBlurRadius
        self.chromaBlurRadius = chromaBlurRadius
        self.introBlurRadius = introBlurRadius
        self.edgeHighlightBlurRadius = edgeHighlightBlurRadius

        self.outerOpacity = max(0, min(outerOpacity, 1))
        self.middleOpacity = max(0, min(middleOpacity, 1))
        self.chromaOpacity = max(0, min(chromaOpacity, 1))
        self.introOpacity = max(0, min(introOpacity, 1))
        self.edgeHighlightOpacity = max(0, min(edgeHighlightOpacity, 1))
    }
}

struct PerimeterGlowPathCacheSizeKey: Hashable {
    let width: Int
    let height: Int
    let cornerRadius: Int
    let perimeterInset: Int

    init(size: CGSize, cornerRadius: CGFloat, perimeterInset: CGFloat) {
        width = Int((size.width * 100).rounded())
        height = Int((size.height * 100).rounded())
        self.cornerRadius = Int((cornerRadius * 100).rounded())
        self.perimeterInset = Int((max(perimeterInset, 0) * 1000).rounded())
    }
}

final class PerimeterGlowPathCache {
    private var pathByKey: [PerimeterGlowPathCacheSizeKey: Path] = [:]

    func roundedRectPath(size: CGSize, cornerRadius: CGFloat, perimeterInset: CGFloat) -> Path {
        let key = PerimeterGlowPathCacheSizeKey(
            size: size,
            cornerRadius: cornerRadius,
            perimeterInset: perimeterInset
        )
        if let cachedPath = pathByKey[key] {
            return cachedPath
        }

        let rect = PerimeterGlowStyle.perimeterRect(size: size, perimeterInset: perimeterInset)
        guard rect.width > 0, rect.height > 0 else {
            return Path()
        }

        let path = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: rect)
        pathByKey[key] = path
        return path
    }
}

private struct PerimeterGlowCanvasRenderer {
    let cornerRadius: CGFloat = 30

    func draw(
        snapshot: PerimeterGlowFrameSnapshot,
        context: inout GraphicsContext,
        size: CGSize,
        pathCache: PerimeterGlowPathCache
    ) {
        guard size.width.isFinite,
              size.height.isFinite,
              size.width > 2,
              size.height > 2 else {
            if !size.width.isFinite || !size.height.isFinite {
                assertionFailure("Perimeter glow renderer received invalid canvas size")
            }
            return
        }

        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        let maxDimension = max(size.width, size.height)
        let introVeilRadius = maxDimension * snapshot.introVeilRadiusMultiplier

        if snapshot.introActive && snapshot.introVeilStrength > 0.001 {
            let warmOpacity = min(0.31 * snapshot.introVeilStrength * snapshot.opacityScale, 0.34)
            let warmPath = Path(
                ellipseIn: CGRect(
                    x: (size.width * 0.5) - introVeilRadius,
                    y: size.height - introVeilRadius,
                    width: introVeilRadius * 2,
                    height: introVeilRadius * 2
                )
            )
            context.drawLayer { layer in
                layer.opacity = warmOpacity
                layer.fill(
                    warmPath,
                    with: .radialGradient(
                        PerimeterGlowStyle.introWarmVeilGradient,
                        center: CGPoint(x: size.width * 0.5, y: size.height),
                        startRadius: 0,
                        endRadius: introVeilRadius
                    )
                )
            }

            let coolRadius = introVeilRadius * 0.94
            let coolOpacity = min(0.26 * snapshot.introVeilStrength * snapshot.opacityScale, 0.30)
            let coolPath = Path(
                ellipseIn: CGRect(
                    x: (size.width * 0.5) - coolRadius,
                    y: size.height - coolRadius,
                    width: coolRadius * 2,
                    height: coolRadius * 2
                )
            )
            context.drawLayer { layer in
                layer.opacity = coolOpacity
                layer.fill(
                    coolPath,
                    with: .radialGradient(
                        PerimeterGlowStyle.introCoolVeilGradient,
                        center: CGPoint(x: size.width * 0.5, y: size.height),
                        startRadius: 0,
                        endRadius: coolRadius
                    )
                )
            }
        }

        let perimeterPath = pathCache.roundedRectPath(
            size: size,
            cornerRadius: cornerRadius,
            perimeterInset: PerimeterGlowStyle.perimeterStrokeInset
        )
        let revealClippedPerimeterPath = introRevealedPerimeterPath(
            from: perimeterPath,
            size: size,
            introProgress: snapshot.introProgress
        )

        guard !revealClippedPerimeterPath.isEmpty else {
            return
        }

        context.drawLayer { layer in
            layer.opacity = snapshot.outerOpacity
            layer.addFilter(.blur(radius: snapshot.outerBlurRadius))
            layer.stroke(
                revealClippedPerimeterPath,
                with: .linearGradient(
                    PerimeterGlowStyle.referenceGradient,
                    startPoint: .zero,
                    endPoint: CGPoint(x: size.width, y: size.height)
                ),
                lineWidth: snapshot.outerLineWidth
            )
        }

        context.drawLayer { layer in
            layer.opacity = snapshot.middleOpacity
            layer.addFilter(.blur(radius: snapshot.middleBlurRadius))
            layer.stroke(
                revealClippedPerimeterPath,
                with: .conicGradient(
                    PerimeterGlowStyle.accentGradient,
                    center: center,
                    angle: .degrees(snapshot.travelAngle)
                ),
                lineWidth: snapshot.middleLineWidth
            )
        }

        if snapshot.showChromaLayer {
            context.drawLayer { layer in
                layer.opacity = snapshot.chromaOpacity
                layer.addFilter(.blur(radius: snapshot.chromaBlurRadius))
                layer.stroke(
                    revealClippedPerimeterPath,
                    with: .linearGradient(
                        PerimeterGlowStyle.referenceGradient,
                        startPoint: .zero,
                        endPoint: CGPoint(x: size.width, y: size.height)
                    ),
                    lineWidth: snapshot.chromaLineWidth
                )
            }
        }

        if snapshot.introActive {
            context.drawLayer { layer in
                layer.opacity = snapshot.introOpacity
                layer.addFilter(.blur(radius: snapshot.introBlurRadius))
                layer.stroke(
                    revealClippedPerimeterPath,
                    with: .conicGradient(
                        PerimeterGlowStyle.introClockwiseGradient,
                        center: center,
                        angle: .degrees(snapshot.clockwiseIntroAngle)
                    ),
                    lineWidth: snapshot.introLineWidth
                )
            }

            context.drawLayer { layer in
                layer.opacity = snapshot.introOpacity
                layer.addFilter(.blur(radius: snapshot.introBlurRadius))
                layer.stroke(
                    revealClippedPerimeterPath,
                    with: .conicGradient(
                        PerimeterGlowStyle.introCounterClockwiseGradient,
                        center: center,
                        angle: .degrees(snapshot.counterClockwiseIntroAngle)
                    ),
                    lineWidth: snapshot.introLineWidth
                )
            }
        }

        context.drawLayer { layer in
            layer.addFilter(.blur(radius: snapshot.edgeHighlightBlurRadius))
            layer.stroke(
                revealClippedPerimeterPath,
                with: .color(.white.opacity(snapshot.edgeHighlightOpacity)),
                lineWidth: snapshot.edgeHighlightLineWidth
            )
        }
    }

    private func introRevealedPerimeterPath(from path: Path, size: CGSize, introProgress: Double) -> Path {
        guard PerimeterGlowStyle.introRevealActive(introProgress: introProgress) else {
            return path
        }

        let revealMaskPath = PerimeterGlowStyle.introRevealMaskPath(
            size: size,
            perimeterInset: PerimeterGlowStyle.perimeterStrokeInset,
            introProgress: introProgress
        )
        guard !revealMaskPath.isEmpty else {
            return Path()
        }

        return path.lineIntersection(revealMaskPath)
    }
}

struct PerimeterGlowView: View {
    @ObservedObject var viewModel: PerimeterGlowViewModel
    @State private var pathCache = PerimeterGlowPathCache()

    private let renderer = PerimeterGlowCanvasRenderer()

    var body: some View {
        let now = Date()
        let renderMode = viewModel.renderMode(now: now)

        TimelineView(.animation(minimumInterval: renderMode.minimumInterval, paused: renderMode.isPaused)) { context in
            Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: true) { graphicsContext, size in
                guard let snapshot = PerimeterGlowFrameSnapshot(
                    date: context.date,
                    visibilityProgress: viewModel.visibilityProgress,
                    voiceLevel: viewModel.voiceLevel,
                    introStartedAt: viewModel.introStartedAt,
                    renderMode: renderMode
                ) else {
                    return
                }

                renderer.draw(
                    snapshot: snapshot,
                    context: &graphicsContext,
                    size: size,
                    pathCache: pathCache
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.clear)
            .allowsHitTesting(false)
        }
    }
}
