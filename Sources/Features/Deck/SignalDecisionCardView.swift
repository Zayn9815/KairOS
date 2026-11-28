import SwiftUI

/// Friendly, 2-second-glanceable KairOS v2.1 Signal Decision Card mounted strictly as an individual
/// pill inside `FloatingHUDOverlayView`.
///
/// Design Guarantees:
/// - Plain-English verdicts (`BUY ▲ (CALL)`, `SELL ▼ (PUT)`, `WAIT — NO SETUP`, `PAUSED — SAFETY GUARD`).
/// - Plain-English Safe-Margin guidance (`Good Entry Zone`, `Wait for Small Pullback`, `Too Late — Skip`, etc.).
/// - Friendly warmup tier badge + inline 1-tap `Load History` when `< 200` bars.
/// - Real expiry countdown anchored to `LockedSignal.targetExpiryEpochSec` (or active TF close).
/// - Per-TF HTF bias strip (`5m`, `10m`, `30m`) rendering `—` whenever that TF has `< 12` bars.
/// - Explicit `44x44pt` Collapse/Expand button (no card-wide `DragGesture` blocking taps or chart scroll).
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
        if orchestrator.isLoadingHistory { return true }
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
        case .blocked, .disciplineTelemetryOnly:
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

    private var isNoSignalState: Bool {
        if case .noSignalFound = orchestrator.armingState { return true }
        return false
    }

    private var warmupBadgeText: String {
        if orchestrator.isLoadingHistory {
            return "Loading History..."
        }
        let count = orchestrator.activeBarCount
        if count >= 200 {
            return "Full Analysis • 200+"
        }
        if count >= 65 {
            return "Full Analysis • \(count)"
        }
        if count >= orchestrator.fastStartMinBars {
            return "Quick Scan • \(count) bars"
        }
        return "Warming Up • \(count)/\(orchestrator.fastStartMinBars)"
    }

    private var warmupBadgeColor: Color {
        if orchestrator.isLoadingHistory { return palette.warning.color }
        if orchestrator.activeBarCount >= 65 { return palette.bullish.color }
        if orchestrator.activeBarCount >= orchestrator.fastStartMinBars { return palette.accent.color }
        return palette.warning.color
    }

    public var body: some View {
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
                    .fill(palette.usesBlur ? palette.webViewScrim.color : Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 10.0 / 255.0))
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
        }
    }

    // MARK: - 44pt Mini Ticker (Explicit Expand Button)

    private var miniTickerBody: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(KairOSMotion.scrollBackMorph(reduceMotion: reduceMotion)) {
                    isMiniTicker = false
                }
            } label: {
                HStack(spacing: 8) {
                    if let sig = activeLocked {
                        Text(sig.direction == .call ? "BUY ▲" : "SELL ▼")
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

                        Text(plainEnglishSafeMarginLabel(sig.safeMargin))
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

                    Text(orchestrator.formattedExpiryCountdown(for: activeLocked))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary.color)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(palette.textSecondary.color)
                        .frame(width: 28, height: 44)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand Signal Card")
        }
    }

    // MARK: - Locked Signal Decision Card

    private func lockedSignalBody(_ sig: LockedSignal) -> some View {
        let isCall = sig.direction == .call
        let dirColor = isCall ? palette.bullish.color : palette.bearish.color
        let marginColor = safeMarginColor(sig.safeMargin)
        let countdownText = orchestrator.formattedExpiryCountdown(for: sig)

        return VStack(spacing: 7) {
            // Row 1: Plain-English Hero Verdict + Confluence Ring + Countdown + Explicit Collapse & Reset
            HStack(spacing: 6) {
                Button(action: onTapBreakdown) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(isCall ? "BUY ▲ (CALL)" : "SELL ▼ (PUT)")
                                    .font(.system(size: 13.5, weight: .black, design: .rounded))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.onAccentText.color)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(dirColor))

                            HStack(spacing: 5) {
                                Text(warmupBadgeText)
                                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(warmupBadgeColor)
                                    .lineLimit(1)
                                Text("• \(Int((sig.payoutDecimal * 100.0).rounded()))%")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.textSecondary.color)
                            }
                        }

                        confluenceRing(pct: sig.confluencePct, tier: sig.tier, color: dirColor)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(countdownText)
                                .font(.system(size: 13.5, weight: .black, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.textPrimary.color)
                            Text(expiryTargetPillText(for: sig))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(palette.textSecondary.color)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Signal Details")

                // Explicit 44x44pt Collapse Button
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

                // Explicit 44x44pt Reset Button
                Button(action: onResetSignal) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.textSecondary.color)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Locked Signal")
            }

            // Row 2: Plain-English Safe-Margin Entry Bar + Accurate Per-TF HTF Bias Strip
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(marginColor)
                        .frame(width: 7, height: 7)
                    Text(plainEnglishSafeMarginLabel(sig.safeMargin))
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(marginColor)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if orchestrator.activeBarCount < 200 {
                    inlineLoadHistoryButton
                } else {
                    accurateHTFBiasStrip
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(marginColor.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(marginColor.opacity(0.45), lineWidth: 0.8))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    // MARK: - Compact Wait / Safety Guard / Loading Card

    private var compactStatusOrVetoBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button(action: onTapBreakdown) {
                    HStack(spacing: 8) {
                        statusLeadingBadge

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(compactHeadlineText)
                                    .font(.system(size: 12, weight: .black, design: .rounded))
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

                        Spacer(minLength: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Signal Details")

                // Explicit 44x44pt Collapse Button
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

            HStack(spacing: 6) {
                Text(warmupBadgeText)
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(warmupBadgeColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(warmupBadgeColor.opacity(0.14)))
                    .lineLimit(1)

                if orchestrator.activeBarCount < 200 {
                    inlineLoadHistoryButton
                } else {
                    accurateHTFBiasStrip
                }

                Spacer(minLength: 4)

                Text(orchestrator.formattedExpiryCountdown(for: nil))
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary.color)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    // MARK: - Subcomponents & Plain-English Formatting

    private var inlineLoadHistoryButton: some View {
        Button {
            if orchestrator.isLoadingHistory {
                orchestrator.stopHistoryLoad()
            } else {
                onTriggerAutoScroll()
            }
        } label: {
            Text(orchestrator.isLoadingHistory ? "Stop" : "Load History")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .foregroundStyle(palette.onAccentText.color)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(orchestrator.isLoadingHistory ? palette.warning.color : palette.accent.color))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(orchestrator.isLoadingHistory ? "Stop History Load" : "Load Chart History")
    }

    @ViewBuilder
    private var statusLeadingBadge: some View {
        switch orchestrator.armingState {
        case .manualScrollRequired:
            ManualScrollChevronPulse(thermalPolicy: thermalPolicy, color: palette.warning.color)
                .frame(width: 30, height: 30)
                .background(Circle().fill(palette.warning.color.opacity(0.18)))
        case .blocked, .disciplineTelemetryOnly:
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(palette.bearish.color)
                .frame(width: 30, height: 30)
                .background(Circle().fill(palette.bearish.color.opacity(0.18)))
        case .noSignalFound:
            Image(systemName: "pause.circle.fill")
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
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.textPrimary.color)
                Text("%")
                    .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.textSecondary.color)
            }
        }
        .frame(width: 38, height: 38)
        .accessibilityLabel("\(tier.displayLabel) \(clamped) percent confidence")
    }

    /// Per-TF directional bias strip using `orchestrator.htfBiasByTimeframe`:
    /// renders `—` cleanly whenever a timeframe has fewer than 12 bars (`nil`).
    private var accurateHTFBiasStrip: some View {
        let items: [(Timeframe, String)] = [(.m5, "5m"), (.m10, "10m"), (.m30, "30m")]
        return HStack(spacing: 4) {
            ForEach(items, id: \.0) { tf, label in
                let bias = orchestrator.htfBiasByTimeframe[tf] ?? nil
                let symbol: String = {
                    switch bias {
                    case .call: return "▲"
                    case .put: return "▼"
                    case .none: return "—"
                    }
                }()
                let col: Color = {
                    switch bias {
                    case .call: return palette.bullish.color
                    case .put: return palette.bearish.color
                    case .none: return palette.textSecondary.color
                    }
                }()
                Text("\(label)\(symbol)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(col)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(col.opacity(0.14)))
            }
        }
    }

    private func expiryTargetPillText(for sig: LockedSignal) -> String {
        if sig.expiryHorizon == .s5 { return "+5s Spot" }
        if sig.expiryHorizon == .s30 { return "+30s Spot" }
        if sig.expiryMode == .timer { return "+\(sig.expiryHorizon.displayLabel) Timer" }
        return sig.rolledToNextCandle ? "Next Candle" : "Current Candle"
    }

    private func plainEnglishSafeMarginLabel(_ state: SafeMarginState) -> String {
        switch state {
        case .optimal:
            return "Good Entry Zone"
        case .marginal:
            return "Wait for Small Pullback"
        case .doNotChase:
            return "Too Late — Skip"
        case .deepPullbackCaution:
            return "Deep Pullback — Caution"
        case .closingSoon, .cutoffLocked, .expiredWaitNext:
            return "Closing Soon"
        case .invalidated:
            return "Setup Broken"
        }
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
            return "WAIT — NO SETUP"
        case .blocked, .disciplineTelemetryOnly:
            return "PAUSED — SAFETY GUARD"
        case .loadingHistory, .autoScrolling:
            return "LOADING HISTORY"
        case .manualScrollRequired:
            return "MORE HISTORY NEEDED"
        case .scanningPhase:
            return "SCANNING CHART"
        case .aborted:
            return "WAIT — SKIPPED"
        case .idle:
            return "READY"
        case .scanning:
            return "SCANNING"
        case .lockedSignal(let sig):
            return sig.direction == .call ? "BUY ▲ (CALL)" : "SELL ▼ (PUT)"
        case .confirmed(let cand, _):
            return cand.direction == .call ? "BUY ▲ (CALL)" : "SELL ▼ (PUT)"
        case .arming(let cand, _):
            return cand.direction == .call ? "PREPARING BUY ▲" : "PREPARING SELL ▼"
        }
    }

    private var compactSubtitleText: String {
        switch orchestrator.armingState {
        case .noSignalFound(let reason):
            return plainEnglishNoSignalReason(reason)
        case .blocked(let reason):
            return plainEnglishBlockReason(reason)
        case .loadingHistory(let loaded, _):
            return "Collecting candles (\(loaded)/\(orchestrator.fastStartMinBars) for Quick Scan)"
        case .autoScrolling:
            return orchestrator.historyProgressText.isEmpty ? "Loading deeper chart candles..." : orchestrator.historyProgressText
        case .manualScrollRequired(let loaded, let target):
            return "Tap Load History or drag chart left (\(loaded)/\(target))"
        case .scanningPhase(let phase):
            return phase.displayLabel
        case .disciplineTelemetryOnly(let reason):
            return reason
        case .aborted(_, let reason):
            return reason
        case .idle:
            return orchestrator.activeChartSymbol.isEmpty
                ? "Open any Quotex chart to begin"
                : "Tap Scan or wait for the next candle close"
        case .scanning:
            return "Checking trend, levels, momentum & safety filters"
        case .lockedSignal(let sig):
            return sig.rationale
        case .confirmed(let cand, _):
            return "\(cand.displayName) • \(cand.bucket.expiryHorizon.displayLabel)"
        case .arming(let cand, _):
            return "Confirming \(cand.displayName) • \(cand.bucket.expiryHorizon.displayLabel)"
        }
    }

    private func plainEnglishNoSignalReason(_ reason: NoSignalReason) -> String {
        switch reason {
        case .insufficientConfluence(let aligned, let required):
            return "Only \(aligned) of \(required) checks agree — waiting for a cleaner move"
        case .opposingStructure:
            return "Higher-timeframe trend disagrees — skipping trade"
        case .opposingStrongConfirmation:
            return "Mixed signals across indicators — skipping to protect win rate"
        case .missingAnchorOrTrigger:
            return "Waiting for a confirmed candle trigger"
        case .hardVeto(let detail):
            return "Filtered out: \(detail)"
        case .belowEVFloor:
            return "Expected edge too small at current payout"
        case .uncalibratedShadowOnly(let samples, let required):
            return "Learning this setup (\(samples)/\(required) tracked trades)"
        case .regimeChopOrRandomWalk:
            return "Market is choppy and sideways — waiting for cleaner direction"
        case .latencyOrJitterExceeded:
            return "Price feed is choppy — waiting for stable quotes"
        case .payoutBelowFloor(let actualPct, let requiredPct):
            return "Payout \(Int(actualPct.rounded()))% is below your \(Int(requiredPct.rounded()))% minimum"
        case .riskLocked(let detail):
            return "Safety rule active: \(detail)"
        case .other(let msg):
            return msg
        }
    }

    private func plainEnglishBlockReason(_ reason: BlockReason) -> String {
        switch reason {
        case .payoutTooLow(let actualPct, let minPct):
            return "Payout \(Int(actualPct.rounded()))% is below your \(Int(minPct.rounded()))% minimum"
        case .toxicMarket:
            return "Choppy or manipulative OTC price action detected"
        case .riskLocked:
            return "Daily risk or cooldown safety rule is active"
        case .cutoffBlocked:
            return "Too close to candle close — waiting for next candle"
        case .telemetryUnhealthy(let msg):
            return "Feed check paused signals: \(msg)"
        case .clockUnsynced:
            return "Syncing server clock before locking signals"
        case .rolloverBlackout:
            return "Paused during daily rollover window"
        case .insufficientHistory(let loaded, let required):
            return "Loading chart history (\(loaded)/\(required) candles)"
        case .latencyExceeded:
            return "Quote latency too high — waiting for stable feed"
        }
    }
}
