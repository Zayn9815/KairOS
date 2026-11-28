import SwiftUI

/// Psychology / Anti-Tilt SessionRiskGuard dashboard + Shadow Signal Holm-Bonferroni &
/// 4-Loss Quarantine Audit + Isolated Real/Demo Passive Fills Ledger.
public struct LedgerRiskView: View {
    public let orchestrator: SignalOrchestrator
    public let shadowSignalStore: ShadowSignalStore
    public let realLedgerStore: LedgerStore<RealMode>
    public let demoLedgerStore: LedgerStore<DemoMode>
    public let thermalState: ProcessInfo.ThermalState

    @State private var pooledBuckets: [PooledCalibrationStats] = []
    @State private var recentFills: [PassiveFillRecord] = []
    @State private var dailyPnLPct: Double = 0.0
    @State private var tradesToday: Int = 0
    @State private var consecutiveLosses: Int = 0
    @State private var activeEquity: Double = 0.0
    @State private var isRecomputingHolm = false

    public init(
        orchestrator: SignalOrchestrator,
        shadowSignalStore: ShadowSignalStore,
        realLedgerStore: LedgerStore<RealMode>,
        demoLedgerStore: LedgerStore<DemoMode>,
        thermalState: ProcessInfo.ThermalState
    ) {
        self.orchestrator = orchestrator
        self.shadowSignalStore = shadowSignalStore
        self.realLedgerStore = realLedgerStore
        self.demoLedgerStore = demoLedgerStore
        self.thermalState = thermalState
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                riskGuardKPIStrip
                shadowCalibrationSection
                passiveFillsSection
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 28)
        }
        .task {
            await reloadData()
        }
        .refreshable {
            await reloadData()
        }
    }

    // MARK: - Top Arctic Glass Psychology & RiskGuard KPI Strip

    private var riskGuardKPIStrip: some View {
        let (stateLabel, stateColor, stakeText): (String, Color, String) = {
            switch orchestrator.riskState {
            case .active(let frac):
                return ("ACTIVE", ArcticGlassTheme.mintCall, String(format: "≤ %.2f%% Kelly", frac * 100))
            case .cautionHalfSize(let frac, let minEV):
                return ("CAUTION ½ SIZE", ArcticGlassTheme.arcticAmber, String(format: "≤ %.2f%% • EV≥%.1f%%", frac * 100, minEV * 100))
            case .recoveryStep1Active(let frac, let mult, let minEV, let symbol):
                return (
                    "STEP-1 RECOVERY",
                    ArcticGlassTheme.arcticAmber,
                    String(format: "%@ • %.2fx (≤ %.2f%% • EV≥%.1f%%)", symbol.isEmpty ? "1-Step" : symbol, mult, frac * 100, minEV * 100)
                )
            case .cooldownLocked(let anchor):
                return ("COOLDOWN LOCKED", ArcticGlassTheme.crimsonPut, anchor.reason.rawValue)
            case .dailyStopLocked(let anchor):
                return ("DAILY STOP LOCKED", ArcticGlassTheme.crimsonPut, anchor.reason.rawValue)
            case .dailyProfitLocked(let anchor):
                return ("PROFIT LOCKED", ArcticGlassTheme.mintCall, anchor.reason.rawValue)
            }
        }()

        return ArcticGlassCard(
            cornerRadius: 18,
            thermalState: thermalState,
            accentBorder: stateColor
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(orchestrator.isDemoAccount ? "DEMO LEDGER" : "REAL LEDGER")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(orchestrator.isDemoAccount ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)
                            InfoTipButton(topic: .antiTiltRisk, iconSize: 13)
                        }
                        Text(String(format: "$%.2f", activeEquity))
                            .font(.system(size: 24, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(stateLabel)
                            .font(.system(size: 11, weight: .heavy, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.canvasTop)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(stateColor))
                        Text(stakeText)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                HStack {
                    kpiCell(
                        title: "Daily PnL",
                        value: String(format: "%+.2f%%", dailyPnLPct * 100),
                        color: dailyPnLPct >= 0 ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut
                    )
                    kpiCell(
                        title: "Trades Today",
                        value: "\(tradesToday) / 10",
                        color: tradesToday >= 8 ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.textPrimary
                    )
                    kpiCell(
                        title: "Loss Streak",
                        value: "\(consecutiveLosses) / 3",
                        color: consecutiveLosses >= 2 ? ArcticGlassTheme.crimsonPut : ArcticGlassTheme.textPrimary
                    )
                }
            }
        }
    }

    private func kpiCell(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Shadow Signal Holm-Bonferroni & 4-Loss Quarantine Audit

    private var shadowCalibrationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Shadow Signal Calibration")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                InfoTipButton(topic: .holmCalibration, iconSize: 14)
                Spacer()
                Button {
                    Task {
                        isRecomputingHolm = true
                        try? await shadowSignalStore.recomputePooledHolmBonferroniAndPromotions()
                        await reloadData()
                        isRecomputingHolm = false
                    }
                } label: {
                    Text(isRecomputingHolm ? "Updating..." : "Recompute Holm")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                }
                .disabled(isRecomputingHolm)
                .buttonStyle(.plain)
            }

            if pooledBuckets.isEmpty {
                ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
                    Text("No shadow signals graded yet. Technical setups passing Pin-Risk, Regime, OU, and Crowd-Trap gates are logged silently here to build forward N toward 200.")
                        .font(.system(size: 12))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
            } else {
                ForEach(pooledBuckets, id: \.pooledKey) { stats in
                    bucketAuditCard(stats)
                }
            }
        }
    }

    private func bucketAuditCard(_ stats: PooledCalibrationStats) -> some View {
        let wr = stats.totalNonTie > 0 ? Double(stats.wins) / Double(stats.totalNonTie) : 0.0
        let statusColor: Color = {
            if stats.isCoolingDownQuarantine || stats.isAutoMuted { return ArcticGlassTheme.crimsonPut }
            switch stats.promotionStatus {
            case .realEligible: return ArcticGlassTheme.mintCall
            case .demoForwardTesting: return ArcticGlassTheme.arcticAmber
            case .shadowOnly: return ArcticGlassTheme.arcticCyan
            }
        }()

        return ArcticGlassCard(cornerRadius: 16, thermalState: thermalState, accentBorder: statusColor) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("\(stats.pooledKey.strategyID.rawValue)")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    Text(stats.promotionStatus.rawValue.uppercased())
                        .font(.system(size: 9, weight: .heavy, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.canvasTop)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(statusColor))
                }

                Text("\(stats.pooledKey.marketKind.displayLabel) • \(stats.pooledKey.expiryHorizon.displayLabel) • \(stats.pooledKey.entryMode.shortLabel)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                HStack {
                    Text(String(format: "WR %.1f%% (%d/%d)", wr * 100, stats.wins, stats.totalNonTie))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Spacer()
                    Text(String(format: "Holm p=%.4f (M=%d)", stats.rawBinomialPValue, stats.totalBucketsTestedM))
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(stats.holmAdjustedSignificant ? ArcticGlassTheme.mintCall : ArcticGlassTheme.textSecondary)
                }

                if stats.isCoolingDownQuarantine {
                    Text("QUARANTINED (coolingDown): Shadow recovery \(stats.shadowRecoveryCount)/15 trades")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ArcticGlassTheme.crimsonPut)
                }

                if let repaint = stats.repaintRate {
                    Text(String(format: "CURRENT_CANDLE Repaint Rate: %.1f%%", repaint * 100))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.arcticAmber)
                }
            }
        }
    }

    // MARK: - Recent Passive Trade Fills

    private var passiveFillsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Passive Trade Fills (\(orchestrator.isDemoAccount ? "Demo" : "Real"))")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundStyle(ArcticGlassTheme.textPrimary)

            if recentFills.isEmpty {
                ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
                    Text("No passive trades observed yet in \(orchestrator.isDemoAccount ? "ledger_demo.sqlite" : "ledger_real.sqlite"). Trades you place manually in Quotex are recorded passively here for Anti-Tilt protection.")
                        .font(.system(size: 12))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
            } else {
                ForEach(recentFills) { fill in
                    ArcticGlassCard(cornerRadius: 14, thermalState: thermalState) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(fill.symbol) • \(fill.direction.rawValue.uppercased())")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                                Text(String(format: "Stake $%.2f", fill.stake))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                            Spacer()
                            if let profit = fill.profit {
                                Text(String(format: "%+.2f", profit))
                                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(profit >= 0 ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut)
                            } else {
                                Text("OPEN")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(ArcticGlassTheme.arcticAmber)
                            }
                        }
                    }
                }
            }
        }
    }

    private func reloadData() async {
        pooledBuckets = (try? await shadowSignalStore.allPooledStats()) ?? []
        if orchestrator.isDemoAccount {
            recentFills = (try? await demoLedgerStore.recentPassiveFills(limit: 30)) ?? []
            let snap = await orchestrator.demoRiskGuard.metricsSnapshot()
            activeEquity = snap.currentEquity > 0 ? snap.currentEquity : orchestrator.demoBalance
            dailyPnLPct = snap.dailyPnLPct
            tradesToday = snap.tradesToday
            consecutiveLosses = snap.consecutiveLosses
        } else {
            recentFills = (try? await realLedgerStore.recentPassiveFills(limit: 30)) ?? []
            let snap = await orchestrator.realRiskGuard.metricsSnapshot()
            activeEquity = snap.currentEquity > 0 ? snap.currentEquity : orchestrator.liveBalance
            dailyPnLPct = snap.dailyPnLPct
            tradesToday = snap.tradesToday
            consecutiveLosses = snap.consecutiveLosses
        }
    }
}
