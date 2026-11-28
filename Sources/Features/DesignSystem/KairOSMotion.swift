import Foundation
import SwiftUI

/// Centralized motion curves, thermal/accessibility-aware transitions, and isolated
/// 30 fps / 0 fps-idle SwiftUI motion primitives for KairOS v2.
public enum KairOSMotion {
    // MARK: - Canonical Timing & Spring Curves
    public static let scannerSweepPeriod: TimeInterval = 1.60
    public static let safeMarginBreathPeriod: TimeInterval = 1.40
    public static let safeMarginVisualCooldownSec: TimeInterval = 1.50
    public static let reducedMotionFadeDuration: TimeInterval = 0.18
    public static let hudMaxMutationIntervalSec: TimeInterval = 0.25 // <= 4 Hz
    public static let counterMutationIntervalSec: TimeInterval = 1.0 // 1 Hz

    public static func scrollBackMorph(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeInOut(duration: reducedMotionFadeDuration)
            : .spring(response: 0.32, dampingFraction: 0.86)
    }

    public static func scrollBackReadySnap(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeInOut(duration: reducedMotionFadeDuration)
            : .spring(response: 0.30, dampingFraction: 0.74)
    }

    public static func signalLockSpring(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeInOut(duration: reducedMotionFadeDuration)
            : .spring(response: 0.35, dampingFraction: 0.72)
    }

    public static func noSignalEaseOut(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeInOut(duration: reducedMotionFadeDuration)
            : .easeOut(duration: 0.24)
    }

    public static func drawerMorph(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeInOut(duration: reducedMotionFadeDuration)
            : .spring(response: 0.32, dampingFraction: 0.86)
    }

    public static func dockFlip(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeInOut(duration: reducedMotionFadeDuration)
            : .spring(response: 0.34, dampingFraction: 0.82)
    }
}

/// Isolated Electronic Scanner sweep ribbon (`1.60s` cycle) running at `<= 30 fps` strictly when
/// `isScanning && thermalPolicy.allowAnimations && !reduceMotion && scenePhase == .active` (`0 fps` idle).
@MainActor
public struct ElectronicScannerSweepView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public let isScanning: Bool
    public let thermalPolicy: ThermalPolicy
    public let accentColor: Color
    public let cornerRadius: CGFloat

    public init(
        isScanning: Bool,
        thermalPolicy: ThermalPolicy,
        accentColor: Color,
        cornerRadius: CGFloat = 16
    ) {
        self.isScanning = isScanning
        self.thermalPolicy = thermalPolicy
        self.accentColor = accentColor
        self.cornerRadius = cornerRadius
    }

    private var shouldRun: Bool {
        isScanning && thermalPolicy.allowAnimations && !reduceMotion && scenePhase == .active
    }

    public var body: some View {
        let sweepColor = accentColor
        let r = cornerRadius

        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldRun)) { context in
            Canvas { graphics, size in
                guard size.width > 4, size.height > 4 else { return }
                let clipRect = CGRect(origin: .zero, size: size)
                graphics.clip(to: Path(roundedRect: clipRect, cornerRadius: r))

                if shouldRun {
                    let t = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: KairOSMotion.scannerSweepPeriod)
                    let progress = CGFloat(t / KairOSMotion.scannerSweepPeriod)
                    let beamWidth = max(48, size.width * 0.34)
                    let centerX = -beamWidth * 0.5 + progress * (size.width + beamWidth)
                    let beamRect = CGRect(x: centerX - beamWidth * 0.5, y: 0, width: beamWidth, height: size.height)

                    let gradient = Gradient(stops: [
                        .init(color: sweepColor.opacity(0.0), location: 0.0),
                        .init(color: sweepColor.opacity(0.18), location: 0.35),
                        .init(color: sweepColor.opacity(0.42), location: 0.50),
                        .init(color: sweepColor.opacity(0.18), location: 0.65),
                        .init(color: sweepColor.opacity(0.0), location: 1.0),
                    ])

                    graphics.fill(
                        Path(beamRect),
                        with: .linearGradient(
                            gradient,
                            startPoint: CGPoint(x: beamRect.minX, y: 0),
                            endPoint: CGPoint(x: beamRect.maxX, y: 0)
                        )
                    )

                    let lineRect = CGRect(x: centerX - 1.0, y: 0, width: 2.0, height: size.height)
                    graphics.fill(Path(lineRect), with: .color(sweepColor.opacity(0.65)))
                } else if isScanning {
                    // Reduced-motion / thermal-safe static subtle accent wash (0 fps)
                    graphics.fill(Path(clipRect), with: .color(sweepColor.opacity(0.10)))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Synchronized `matchedGeometryEffect` scanning phase strip paired with `ElectronicScannerSweepView`.
@MainActor
public struct ScannerPhasePillStrip: View {
    private enum VisualStage: String, CaseIterable, Identifiable {
        case history = "HIST"
        case htf = "HTF"
        case quant = "QUANT"
        case confluence = "CONF"
        case risk = "RISK"
        var id: String { rawValue }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var phaseNamespace

    public let activePhaseLabel: String
    public let palette: KairOSPalette

    public init(activePhase: ScanPhase, palette: KairOSPalette) {
        self.activePhaseLabel = activePhase.displayLabel
        self.palette = palette
    }

    public init(activePhaseLabel: String, palette: KairOSPalette) {
        self.activePhaseLabel = activePhaseLabel
        self.palette = palette
    }

    private var activeStage: VisualStage {
        let lower = activePhaseLabel.lowercased()
        if lower.contains("hist") || lower.contains("scroll") || lower.contains("load") {
            return .history
        } else if lower.contains("htf") || lower.contains("struct") || lower.contains("frame") {
            return .htf
        } else if lower.contains("conf") || lower.contains("align") || lower.contains("score") {
            return .confluence
        } else if lower.contains("risk") || lower.contains("margin") || lower.contains("ev") {
            return .risk
        } else {
            return .quant
        }
    }

    public var body: some View {
        let current = activeStage
        HStack(spacing: 4) {
            ForEach(VisualStage.allCases) { stage in
                let isSelected = (stage == current)
                Text(stage.rawValue)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(isSelected ? palette.onAccentText.color : palette.textSecondary.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(palette.accent.color)
                                .matchedGeometryEffect(id: "scannerPhaseHighlight", in: phaseNamespace)
                        } else {
                            Capsule()
                                .fill(palette.flatThermalSurface.color.opacity(0.65))
                        }
                    }
            }
        }
        .animation(KairOSMotion.scrollBackMorph(reduceMotion: reduceMotion), value: current)
    }
}

/// Safe-Margin emerald breathing ring (`1.40s` cycle, `1.50s` visual cooldown, 0 fps when inactive/reduced).
@MainActor
public struct SafeMarginBreathingHalo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public let isActive: Bool
    public let thermalPolicy: ThermalPolicy
    public let color: Color
    public let cornerRadius: CGFloat

    @State private var lastPulseActivationSec: TimeInterval = 0
    @State private var pulsePermitted: Bool = false

    public init(
        isActive: Bool,
        thermalPolicy: ThermalPolicy,
        color: Color,
        cornerRadius: CGFloat = 18
    ) {
        self.isActive = isActive
        self.thermalPolicy = thermalPolicy
        self.color = color
        self.cornerRadius = cornerRadius
    }

    private var shouldAnimate: Bool {
        isActive && pulsePermitted && thermalPolicy.allowAnimations && !reduceMotion && scenePhase == .active
    }

    public var body: some View {
        let haloColor = color
        let r = cornerRadius

        Group {
            if shouldAnimate {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: KairOSMotion.safeMarginBreathPeriod)
                    let norm = 0.5 - 0.5 * cos((phase / KairOSMotion.safeMarginBreathPeriod) * 2.0 * .pi)
                    RoundedRectangle(cornerRadius: r, style: .continuous)
                        .stroke(haloColor.opacity(0.28 + 0.58 * norm), lineWidth: 1.5 + 1.5 * CGFloat(norm))
                }
            } else if isActive {
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .stroke(haloColor.opacity(0.75), lineWidth: 2.0)
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            evaluateCooldown(active: isActive)
        }
        .onChange(of: isActive) { _, nowActive in
            evaluateCooldown(active: nowActive)
        }
    }

    private func evaluateCooldown(active: Bool) {
        guard active else {
            pulsePermitted = false
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPulseActivationSec >= KairOSMotion.safeMarginVisualCooldownSec || lastPulseActivationSec == 0 {
            lastPulseActivationSec = now
            pulsePermitted = true
        }
    }
}

/// Manual scroll-back amber `chevron.left.2` pulse indicator (`0 fps` when reduced motion or thermal-capped).
@MainActor
public struct ManualScrollChevronPulse: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public let thermalPolicy: ThermalPolicy
    public let color: Color

    public init(thermalPolicy: ThermalPolicy, color: Color) {
        self.thermalPolicy = thermalPolicy
        self.color = color
    }

    private var shouldRun: Bool {
        thermalPolicy.allowAnimations && !reduceMotion && scenePhase == .active
    }

    public var body: some View {
        if shouldRun {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldRun)) { context in
                let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1)
                let wave = 0.5 - 0.5 * cos((t / 1.1) * 2.0 * .pi)
                Image(systemName: "chevron.left.2")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(color.opacity(0.55 + 0.45 * wave))
                    .offset(x: CGFloat(-3.0 * wave))
            }
        } else {
            Image(systemName: "chevron.left.2")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(color)
        }
    }
}

/// Signal lock pop modifier (`0.35/0.72` scale `0.94 -> 1.0` + directional glow rim; `0.18s` fade on Reduce Motion).
@MainActor
public struct SignalLockAppearanceModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let isLockedSignal: Bool
    public let isNoSignal: Bool
    public let rimColor: Color
    public let cornerRadius: CGFloat
    public let lockToken: String

    @State private var appeared = false

    public func body(content: Content) -> some View {
        let scale: CGFloat = (!reduceMotion && isLockedSignal && !appeared) ? 0.94 : 1.0
        content
            .scaleEffect(scale)
            .opacity(appeared ? 1.0 : 0.0)
            .overlay {
                if isLockedSignal {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(rimColor.opacity(appeared ? 0.85 : 0.25), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .onAppear {
                animateIn()
            }
            .onChange(of: lockToken) { _, _ in
                appeared = false
                animateIn()
            }
    }

    private func animateIn() {
        let anim = isNoSignal
            ? KairOSMotion.noSignalEaseOut(reduceMotion: reduceMotion)
            : KairOSMotion.signalLockSpring(reduceMotion: reduceMotion)
        withAnimation(anim) {
            appeared = true
        }
    }
}

public extension View {
    @MainActor
    func kairosSignalLockEffect(
        isLockedSignal: Bool,
        isNoSignal: Bool,
        rimColor: Color,
        cornerRadius: CGFloat = 18,
        lockToken: String
    ) -> some View {
        modifier(
            SignalLockAppearanceModifier(
                isLockedSignal: isLockedSignal,
                isNoSignal: isNoSignal,
                rimColor: rimColor,
                cornerRadius: cornerRadius,
                lockToken: lockToken
            )
        )
    }
}
