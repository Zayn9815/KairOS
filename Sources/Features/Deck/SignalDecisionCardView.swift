import SwiftUI

/// Compact KairOS v2 Signal Decision Card (`~118pt` locked signal / `~84pt` veto & scan states,
/// swipeable to a `38pt` mini ticker) mounted strictly as an individual pill inside `FloatingHUDOverlayView`.
@MainActor
public struct SignalDecisionCardView: View {
    @Bindable public var orchestrator: SignalOrchestrator
    public let thermalPolicy: ThermalPolicy
    public let onTapBreakdown: () -> Void
    public let onResetSignal: () -> Void
    public let onTriggerAutoScroll: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMiniTicker: Bool = false

    public init(
        orchestrator: SignalOrchestrator,
        thermalPolicy: ThermalPolicy,
        onTapBreakdown: @escaping () -> Void,
        onResetSignal: @escaping () -> Void,
        onTriggerAutoScroll: @escaping () -> Void
    ) {
        self.orchestrator = orchestrator
        self.thermalPolicy = thermalPolicy
        self.onTapBreakdown = onTapBreakdown
        self.onResetSignal = onResetSignal
        self.onTriggerAutoScroll = onTriggerAutoScroll
    }

    private var palette: KairOSPalette {
        KairOSThemeManager.shared.currentPalette
    }

    private var activeLocked: LockedSignal? {
        if case .lockedSignal(let sig) = orchestrator.armingState,
           sig.symbol == orchestrator.activeChartSymbol
        {
            return sig
        }
        return nil
    }

    private var activeDiagnostics: PairLiveDiagnostics? {
        orchestrator.diagnosticsBySymbol[orchestrator.activeChartSymbol]
    }

    private var isScanningAnimationActive: Bool {
        switch orchestrator.armingState {
        case .scanning, .scanningPhase, .autoScrolling, .loadingHistory:
            return true
        default:
            return false
        }
    }

    private var lockToken: String {
        switch orchestrator.armingState {
        case .lockedSignal(let sig):
            return "locked-\(sig.id.uuidString)"
        case .noSignalFound(let reason):
            return "nosignal-\(reason.displayLabel)"
        case .blocked(let reason):
            return "blocked-\(reason.displayLabel)"
        case .manualScrollRequired(let loaded, let target):
            return "manual-\(loaded)-\(target)"
        default:
            return "state-\(orchestrator.activeChartSymbol)-\(orchestrator.sessionEpoch)"
        }
    }

    private var primaryTint: Color {
        if let sig = activeLocked {
            if sig.safeMargin.isTerminal {
                return palette.warning.color
            }
            return sig.direction == .call ? palette.bullish.color : palette.bearish.color
        }
        switch orchestrator.armingState {
        case .blocked:
            return palette.bearish.color
        case .manualScrollRequired:
            return palette.warning.color
        case .noSignalFound:
            return palette.neutral.color
        default:
            return palette.accent.color
        }
    }

    private var isOptimalSafeMargin: Bool {
        guard let sig = activeLocked else { return false }
        if case .optimal = sig.safeMargin { return true }
        return false
    }

    public var body: some View {
        let dragGesture = DragGesture(minimumDistance: 14, coordinateSpace: .local)
            .onEnded { value in
                let dy = value.translation.height
                if dy < -18 && !isMiniTicker {
                    withAnimation(KairOSMotion.scrollBackMorph(reduceMotion: reduceMotion)) {
                        isMiniTicker = true
                    }
                } else if dy > 18 && isMiniTicker {
                    withAnimation(KairOSMotion.scrollBackMorph(reduceMotion: reduceMotion)) {
                        isMiniTicker = false
                    }
                }
            }

        AdaptiveHudContainer(thermalState: thermalPolicy.state, spacing: 6) {
            Group {
                if isMiniTicker {
                    miniTickerBody
                } else if let sig = activeLocked {
                    lockedSignalBody(sig)
                } else {
                    compactStatusOrVetoBody
                }
            }
            .background {
                RoundedRectangle(cornerRadius: isMiniTicker ? 19 : 18, style: .continuous)
                    .fill(palette.webViewScrim.color)
            }
            .overlay {
                if isScanningAnimationActive && !isMiniTicker {
                    ElectronicScannerSweepView(
                        isScanning: true,
                        thermalPolicy: thermalPolicy,
                        accentColor: palette.accent.color,
                        cornerRadius: 18
                    )
                }
            }
            .overlay {
                if !isMiniTicker {
                    SafeMarginBreathingHalo(
                        isActive: isOptimalSafeMargin,
                        thermalPolicy: thermalPolicy,
                        color: palette.bullish.color,
                        cornerRadius: 18
                    )
                }
            }
            .adaptiveHudChrome(
                thermalState: thermalPolicy.state,
                cornerRadius: isMiniTicker ? 19 : 18,
                tint: primaryTint,
                dashedBorderColor: orchestrator.isDemoAccount ? palette.warning.color : nil
            )
            .kairosSignalLockEffect(
                isLockedSignal: activeLocked != nil && !isMiniTicker,
                isNoSignal: isNoSignalState && !isMiniTicker,
                rimColor: primaryTint,
                cornerRadius: isMiniTicker ? 19 : 18,
                lockToken: lockToken
            )
            .gesture(dragGesture)
        }
    }

    private var isNoSignalState: Bool {
        if case .noSignalFound = orchestrator.armingState { return true }
        return false
    }

    // MARK: - 38pt Mini Ticker

    private var miniTickerBody: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(KairOSMotion.scrollBackMorph(reduceMotion: reduceMotion)) {
                    isMiniTicker = false
                }
            } label: {
                HStack(spacing: 8) {
                    if let sig = activeLocked {
                        Text(sig.direction == .call ? "CALL ▲" : "PUT ▼")
                            .font(.system(size: 11, weight: .black, design: .rounded))
                            .foregroundStyle(palette.onAccentText.color)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(primaryTint))

                        Text("\(sig.confluencePct)% • \(expiryTargetPillText(for: sig))")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.textPrimary.color)
                            .lineLimit(1)

                        Text(sig.safeMargin.badgeLabel)
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(safeMarginColor(sig.safeMargin))
                            .lineLimit(1)
                    } else {
                        Circle()
                            .fill(primaryTint)
                            .frame(width: 7, height: 7)
                        Text(compactHeadlineText)
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(palette.textPrimary.color)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Text(String(format: "%02ds", orchestrator.candleCountdownSeconds))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary.color)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(palette.textSecondary.color)
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 118pt Locked Signal Decision Card

    private func lockedSignalBody(_ sig: LockedSignal) -> some View {
        let isCall = sig.direction == .call
        let dirColor = isCall ? palette.bullish.color : palette.bearish.color
        let marginColor = safeMarginColor(sig.safeMargin)
        let countdownText = formattedCountdown(for: sig)

        return VStack(spacing: 7) {
            // Row 1: Direction Hero + Tiered Confluence Ring + Expiry Target Pill + Reset
            HStack(spacing: 9) {
                Button(action: onTapBreakdown) {
                    HStack(spacing: 9) {
                        // Directional Lock Badge
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Image(systemName: isCall ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                                    .font(.system(size: 12, weight: .black))
                                Text(isCall ? "CALL" : "PUT")
                                    .font(.system(size: 16, weight: .black, design: .rounded))
                            }
                            .foregroundStyle(palette.onAccentText.color)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(dirColor))

                            Text(sig.isDemoWarmupUncalibrated
                                 ? "WARMUP N=\(sig.sampleCount)/30"
                                 : String(format: "Est. Win %.0f%% · EV %+.1f%%", sig.estimatedWinRate * 100.0, sig.expectedValue * 100.0))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(sig.isDemoWarmupUncalibrated ? palette.warning.color : palette.textSecondary.color)
                                .lineLimit(1)
                        }

                        // Tiered Confluence % Ring
                        confluenceRing(pct: sig.confluencePct, tier: sig.tier, color: dirColor)

                        // Expiry Target Pill + Countdown
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(expiryTargetPillText(for: sig))
                                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                    .foregroundStyle(palette.textPrimary.color)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(palette.flatThermalSurface.color))
                                    .overlay(Capsule().stroke(palette.border.color, lineWidth: 0.7))

                                Text(countdownText)
                                    .font(.system(size: 12, weight: .black, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.textPrimary.color)
                            }

                            Text("\(sig.tier.displayLabel) • \(sig.effectiveConfirmations)F • \(Int((sig.payoutDecimal * 100.0).rounded()))%")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.textSecondary.color)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Explicit Reset Target (>= 44x44pt hit area)
                Button(action: onResetSignal) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(palette.textSecondary.color)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset Locked Signal")
            }

            // Row 2: Live Safe-Margin Entry Bar
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(marginColor)
                        .frame(width: 7, height: 7)
                    Text(sig.safeMargin.badgeLabel)
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(marginColor)
                        .lineLimit(1)
                }

                if case .marginal(let targetPrice) = sig.safeMargin {
                    Text(String(format: "Target %.5f", targetPrice))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary.color)
                } else {
                    Text(String(format: "Ref %.5f", sig.referencePrice))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary.color)
                }

                Spacer(minLength: 4)

                // 5m / 10m / 30m HTF Manipulation Strip
                htfManipulationStrip(direction: sig.direction, regime: sig.regime)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(marginColor.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(marginColor.opacity(0.45), lineWidth: 0.8))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minHeight: 112, maxHeight: 124)
    }

    // MARK: - 84pt Compact Veto / Scan / Scroll-Back Card

    private var compactStatusOrVetoBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: onTapBreakdown) {
                    HStack(spacing: 8) {
                        statusLeadingBadge

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(compactHeadlineText)
                                    .font(.system(size: 12.5, weight: .black, design: .rounded))
                                    .foregroundStyle(primaryTint)
                                    .lineLimit(1)

                                if !orchestrator.activeChartSymbol.isEmpty {
                                    Text(orchestrator.instrumentsBySymbol[orchestrator.activeChartSymbol]?.displayName ?? orchestrator.activeChartSymbol)
                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                        .foregroundStyle(palette.textPrimary.color)
                                        .lineLimit(1)
                                }
                            }

                            Text(compactSubtitleText)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.textSecondary.color)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if case .manualScrollRequired = orchestrator.armingState {
                    Button(action: onTriggerAutoScroll) {
                        Text("Auto-Load")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .foregroundStyle(palette.onAccentText.color)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                            .background(Capsule().fill(palette.warning.color))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        withAnimation(KairOSMotion.scrollBackMorph(reduceMotion: reduceMotion)) {
                            isMiniTicker = true
                        }
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(palette.textSecondary.color)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Collapse Signal Card")
                }
            }

            HStack(spacing: 6) {
                if case .scanningPhase(let phase) = orchestrator.armingState {
                    ScannerPhasePillStrip(activePhase: phase, palette: palette)
                } else {
                    htfManipulationStrip(
                        direction: orchestrator.lastConfluenceEvaluation?.direction,
                        regime: activeDiagnostics?.regime?.regime
                    )
                }
                Spacer(minLength: 4)
                Text(String(format: "%02ds", orchestrator.candleCountdownSeconds))
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary.color)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minHeight: 80, maxHeight: 90)
    }

    // MARK: - Subcomponents & Formatting

    @ViewBuilder
    private var statusLeadingBadge: some View {
        switch orchestrator.armingState {
        case .manualScrollRequired:
            ManualScrollChevronPulse(thermalPolicy: thermalPolicy, color: palette.warning.color)
                .frame(width: 30, height: 30)
                .background(Circle().fill(palette.warning.color.opacity(0.18)))
        case .blocked:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(palette.bearish.color)
                .frame(width: 30, height: 30)
                .background(Circle().fill(palette.bearish.color.opacity(0.18)))
        case .noSignalFound:
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(palette.neutral.color)
                .frame(width: 30, height: 30)
                .background(Circle().fill(palette.neutral.color.opacity(0.16)))
        default:
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(palette.accent.color)
                .frame(width: 30, height: 30)
                .background(Circle().fill(palette.accent.color.opacity(0.16)))
        }
    }

    private func confluenceRing(pct: Int, tier: ConfluenceTier, color: Color) -> some View {
        let clamped = max(0, min(100, pct))
        return ZStack {
            Circle()
                .stroke(palette.border.color, lineWidth: 3.5)
            Circle()
                .trim(from: 0, to: CGFloat(clamped) / 100.0)
                .stroke(color, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: -1) {
                Text("\(clamped)")
                    .font(.system(size: 11.5, weight: .black, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.textPrimary.color)
                Text("%")
                    .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.textSecondary.color)
            }
        }
        .frame(width: 40, height: 40)
        .accessibilityLabel("\(tier.displayLabel) \(clamped) percent confluence")
    }

    private func htfManipulationStrip(direction: TradeDirection?, regime: MarketRegime?) -> some View {
        let isTrapRisk = activeDiagnostics?.crowdTrapReading?.isRoundNumberPinRisk == true
            || (activeDiagnostics?.toxicReading?.score ?? 0) >= 65
        let biasColor: Color = {
            if isTrapRisk { return palette.warning.color }
            guard let direction else { return palette.neutral.color }
            return direction == .call ? palette.bullish.color : palette.bearish.color
        }()
        let arrow = direction == .call ? "▲" : (direction == .put ? "▼" : "•")
        let regimeTag: String = {
            if isTrapRisk { return "TRAP" }
            guard let regime else { return "HTF" }
            switch regime {
            case .trending: return "TRD"
            case .meanReverting: return "MRV"
            case .chopOrRandomWalk: return "RNG"
            }
        }()

        return HStack(spacing: 4) {
            ForEach(["5m", "10m", "30m"], id: \.self) { label in
                Text("\(label)\(arrow)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(biasColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(biasColor.opacity(0.14)))
            }
            Text(regimeTag)
                .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                .foregroundStyle(isTrapRisk ? palette.warning.color : palette.textSecondary.color)
        }
    }

    private func expiryTargetPillText(for sig: LockedSignal) -> String {
        if sig.expiryHorizon == .s5 { return "+5s Spot" }
        if sig.expiryHorizon == .s30 { return "+30s Spot" }
        if sig.expiryMode == .timer { return "+\(sig.expiryHorizon.displayLabel) Spot" }
        return sig.rolledToNextCandle ? "Next :00" : "Current :00"
    }

    private func formattedCountdown(for sig: LockedSignal) -> String {
        let rem = max(0, orchestrator.candleCountdownSeconds)
        return String(format: "%02ds", rem)
    }

    private func safeMarginColor(_ state: SafeMarginState) -> Color {
        switch state {
        case .optimal:
            return palette.bullish.color
        case .marginal:
            return palette.accent.color
        case .deepPullbackCaution, .closingSoon:
            return palette.warning.color
        case .doNotChase, .cutoffLocked, .expiredWaitNext, .invalidated:
            return palette.bearish.color
        }
    }

    private var compactHeadlineText: String {
        switch orchestrator.armingState {
        case .noSignalFound:
            return "NO SIGNAL FOUND"
        case .blocked:
            return "BLOCKED"
        case .loadingHistory(let loaded, let target):
            return "LOADING \(loaded)/\(target)"
        case .autoScrolling(let attempt):
            return "AUTO-SCROLL #\(attempt)"
        case .manualScrollRequired(let loaded, let target):
            return "SCROLL LEFT (\(loaded)/\(target))"
        case .scanningPhase(let phase):
            return phase.displayLabel.uppercased()
        case .disciplineTelemetryOnly:
            return "DISCIPLINE MODE"
        case .aborted(_, let reason):
            return "SKIPPED: \(reason.uppercased())"
        case .idle:
            return "READY"
        case .scanning:
            return "SCANNING"
        case .lockedSignal(let sig):
            return sig.direction == .call ? "CALL ▲" : "PUT ▼"
        case .confirmed(let cand, _):
            return cand.direction == .call ? "CALL ▲" : "PUT ▼"
        case .arming(let cand, _):
            return cand.direction == .call ? "ARM CALL" : "ARM PUT"
        }
    }

    private var compactSubtitleText: String {
        switch orchestrator.armingState {
        case .noSignalFound(let reason):
            return reason.displayLabel
        case .blocked(let reason):
            return reason.displayLabel
        case .loadingHistory(let loaded, let target):
            return "Hydrating \(loaded)/\(target) closed bars before confluence lock"
        case .autoScrolling:
            return orchestrator.scrollbackStatusMessage ?? "Loading deeper chart candles..."
        case .manualScrollRequired(let loaded, let target):
            return "Drag chart left to load \(target - loaded) more bars"
        case .scanningPhase(let phase):
            return phase.displayLabel
        case .disciplineTelemetryOnly(let reason):
            return reason
        case .aborted(let sym, let reason):
            return "\(sym) • \(reason)"
        case .idle:
            return orchestrator.activeChartSymbol.isEmpty
                ? "Open any Quotex chart or tap Scan"
                : "Tap Scan or wait for next closed candle"
        case .scanning:
            return "Evaluating 5-family orthogonal confluence"
        case .lockedSignal(let sig):
            return sig.rationale
        case .confirmed(let cand, _):
            return "\(cand.displayName) • \(cand.bucket.expiryHorizon.displayLabel)"
        case .arming(let cand, _):
            return "Arming \(cand.displayName) • \(cand.bucket.expiryHorizon.displayLabel)"
        }
    }
}
