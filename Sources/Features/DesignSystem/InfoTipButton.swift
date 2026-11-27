import SwiftUI

/// Plain-English educational summaries for every complex trading, quantitative math,
/// psychology, and protocol setting inside Kairos.
public struct KairosInfoTopic: Sendable, Identifiable {
    public let id: String
    public let title: String
    public let summary: String
    public let howItHelps: String
    public let recommendation: String

    public init(
        id: String,
        title: String,
        summary: String,
        howItHelps: String,
        recommendation: String
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.howItHelps = howItHelps
        self.recommendation = recommendation
    }

    // MARK: - Canonical Catalog

    public static let signalBanner = KairosInfoTopic(
        id: "signal_banner",
        title: "Live BUY / SELL Signal Indicator",
        summary: "Shows Kairos's current call: BUY ▲ (CALL), SELL ▼ (PUT), ARMING (getting ready near candle close), or WAIT (no statistical edge right now).",
        howItHelps: "Protects you from forcing low-probability trades. Every signal passes Volatility Pin-Risk, Regime Classification, Kalman/OU Half-Life, and (on OTC) Toxic Radar & Crowd-Trap Shield before lighting up.",
        recommendation: "Wait for a glowing BUY ▲ or SELL ▼ card and enter manually on Quotex right at the start of the next candle (within 0–3 seconds on 1m)."
    )

    public static let demoPreviewSignals = KairosInfoTopic(
        id: "demo_preview",
        title: "Show Live Signal Preview on Demo",
        summary: "Displays real-time technical BUY ▲ / SELL ▼ signals directly on your Deck HUD while trading on a Quotex Demo account—even before 200 historical Strategy Lab trades are collected.",
        howItHelps: "Lets you immediately watch and practice with the full v1.3 math engine on Demo while Kairos silently grades every signal in shadow_signals.sqlite. Real-money mode ALWAYS stays protected behind the full N≥200 + Holm–Bonferroni gate.",
        recommendation: "Keep ON while practicing on Demo so you can see live BUY/SELL guidance immediately."
    )

    public static let scanMode = KairosInfoTopic(
        id: "scan_mode",
        title: "Focus Mode vs. Pinned Watchlist",
        summary: "Focus Mode scans only the single pair open on your Quotex chart (zero outbound messages). Pinned Watchlist tracks up to 5 pairs you pick.",
        howItHelps: "Focus Mode is 100% passive and stealthy, using minimum battery and zero extra WebSocket traffic. Watchlist lets you monitor multiple Live FX pairs (via Deriv reference feed) or switch quickly.",
        recommendation: "Start with Focus Mode for 1m/5m trading. Switch to Watchlist once you want multi-pair monitoring."
    )

    public static let currentCandleMode = KairosInfoTopic(
        id: "current_candle",
        title: "Intrabar Entry (CURRENT_CANDLE)",
        summary: "Evaluates the currently forming 5m, 30m, or 1h candle live (1x/sec inside the first 20% of the bar, requiring 3 consecutive seconds of confirmation). Permanently disabled on 1m because of Quotex's 30s purchase lockout.",
        howItHelps: "Can catch fast moves early on 5m/30m/1h, but because the candle hasn't closed yet, signals can repaint before close. Kairos tracks exact repaint rate in the Ledger.",
        recommendation: "Keep OFF until you've tested NEXT_CANDLE (zero-repaint closed-bar signals) first."
    )

    public static let otcSubscriptions = KairosInfoTopic(
        id: "otc_subs",
        title: "Experimental OTC Watchlist Subscriptions",
        summary: "Allows Kairos to request market-data-only updates for pinned OTC pairs not currently shown on the chart. Never sends trade/order frames.",
        howItHelps: "Only needed if you want Watchlist scanning across multiple OTC pairs simultaneously.",
        recommendation: "Keep OFF by default to stay 100% passive with zero risk of Quotex session resets."
    )

    public static let backgroundRelay = KairosInfoTopic(
        id: "bg_relay",
        title: "Experimental Background Socket Relay",
        summary: "Attempts to maintain a separate read-only data stream 500 ms after you minimize the app for 30m/1h Floating PiP monitoring, and disconnects immediately when you return.",
        howItHelps: "Useful only if you monitor slow 30m/1h setups in PiP while using other apps. iOS limits background sockets to ~36–60s.",
        recommendation: "Keep OFF for 1m/5m Split-Deck trading."
    )

    public static let regimeAndOU = KairosInfoTopic(
        id: "regime_ou",
        title: "Regime Classifier, Kalman & OU Half-Life",
        summary: "Measures whether price is Trending (Hurst H > 0.55, Lo–MacKinlay Z* > 1.65, low CHOP), Mean-Reverting (H < 0.45, negative Z*), or Random Chop (blocked). Fits a 2-State Kalman Filter and 50-bar Ornstein–Uhlenbeck half-life.",
        howItHelps: "Stops you from fading strong trends or buying breakouts in choppy noise. Mean-reversion trades require an OU half-life ≤ 6 bars so price actually reverts before your binary expiry ends.",
        recommendation: "Fully automatic — requires 200 closed bars for full statistical confidence."
    )

    public static let pinRisk = KairosInfoTopic(
        id: "pin_risk",
        title: "EWMA Volatility & Pin-Risk Kill-Switch",
        summary: "Automatically blocks trading when volatility falls into the bottom 25% of the last 120 bars OR when 3 of the last 4 candles are flat Dojis.",
        howItHelps: "Binary options lose systematically by 0.1 pip in dead-flat markets. This shield keeps you out of coin-flip flat zones.",
        recommendation: "Always active automatically."
    )

    public static let toxicRadar = KairosInfoTopic(
        id: "toxic_radar",
        title: "OTC Toxic Pair Radar (0–100)",
        summary: "Scores synthetic OTC feeds from 0 (Clean) to 100 (Toxic) using Last-5-Second Reversals (L5R), Wick-to-Body Ratio, Choppiness, and Tick Jitter. If OTC payout drops ≥5% in 10 minutes or below 82%, score jumps to ≥75 (Auto-Skip).",
        howItHelps: "Detects manipulated or choppy OTC feeds and rapid broker payout compression before you risk a trade.",
        recommendation: "Trade only Clean (0–34) or high-quality Caution (35–64) OTC pairs; skip Toxic (65+)."
    )

    public static let crowdTrap = KairosInfoTopic(
        id: "crowd_trap",
        title: "OTC B-Book Crowd-Trap Shield",
        summary: "Monitors Quotex's live trader sentiment stream (depth/change) and psychological .000/.500 round numbers.",
        howItHelps: "On synthetic OTC feeds, the broker is your counterparty. This shield hard-blocks trades siding with a >70% retail crowd herd and guards against round-number stop hunts.",
        recommendation: "Always active automatically on OTC pairs."
    )

    public static let walkForwardLab = KairosInfoTopic(
        id: "walk_forward_lab",
        title: "Purged Walk-Forward & Block Bootstrap Lab",
        summary: "Tests a strategy strictly out-of-sample across your real collected candles with purge/embargo gaps, realistic 0.5s–2.0s human tap-lag stress, payout stress, and 10,000 Stationary Block Bootstrap drawdown simulations.",
        howItHelps: "Prevents curve-fitting and fake backtests. Refuses to pass any strategy with fewer than 200 OOS trades or P95 Max Drawdown > 25%.",
        recommendation: "Run once you have collected enough closed candles across your preferred pairs."
    )

    public static let antiTiltRisk = KairosInfoTopic(
        id: "anti_tilt",
        title: "5-State Anti-Tilt Psychology & Quarter-Kelly",
        summary: "Tracks your Demo or Real trades passively in physically separate databases. Caps stake guidance at Quarter-Kelly (≤2%), halves size after 2 losses or -2.5% DD, locks for 45m after 3 losses or >1.35x Martingale sizing, and enforces -5% daily stop / +6% profit lock.",
        howItHelps: "Protects your account from emotional revenge trading and Martingale blowups using a tamper-resistant Triple-Anchor timer.",
        recommendation: "Never override the lockout—use Demo sandbox reset only if you want a fresh Demo journal."
    )

    public static let holmCalibration = KairosInfoTopic(
        id: "holm_calibration",
        title: "Shadow Calibration & Holm–Bonferroni Gate",
        summary: "Every technical signal is graded silently in shadow_signals.sqlite. Strategies quarantine automatically after 4 consecutive losses (or ≤7/20 wins) until 15 shadow recovery trades beat breakeven + 5%. Real alerts unlock only at N≥200 passing Holm–Bonferroni statistical significance.",
        howItHelps: "Guarantees you only trade strategies with proven live forward edge—not lucky streaks.",
        recommendation: "Tap 'Recompute Holm' anytime to refresh live statistical significance across evaluated buckets."
    )

    public static let pipHud = KairosInfoTopic(
        id: "pip_hud",
        title: "Floating Picture-in-Picture (PiP) HUD",
        summary: "Floats a compact 16:9 Kairos telemetry window over other apps when you minimize Kairos (best for 30m/1h monitoring).",
        howItHelps: "Lets you keep an eye on signal countdowns and Demo/Real status outside the app. Note: for 1m/5m trading, Split-Deck is faster (<0.5s tap lag).",
        recommendation: "Use Split-Deck for 1m/5m and PiP only for 30m/1h monitoring."
    )

    public static let signingBackup = KairosInfoTopic(
        id: "signing_backup",
        title: "7-Day SideStore Timer & WAL-Safe Backups",
        summary: "Tracks your 7-day sideload signing window (alerts on Day 5 and Day 6) and creates safe snapshots of all 4 SQLite databases into Documents/Backups.",
        howItHelps: "Ensures you never lose candle history or calibration data when refreshing Kairos in SideStore/LiveContainer.",
        recommendation: "Enable 'Fix Local Notifications' and 'Fix File Picker' for Kairos inside LiveContainer, and export a backup weekly."
    )
}

/// Crisp `(i)` info icon button that presents a clear, plain-English Arctic Glass explanation sheet.
public struct InfoTipButton: View {
    public let topic: KairosInfoTopic
    public var iconSize: CGFloat = 15

    @State private var isPresented = false

    public init(topic: KairosInfoTopic, iconSize: CGFloat = 15) {
        self.topic = topic
        self.iconSize = iconSize
    }

    public var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.arcticCyan.opacity(0.9))
                .padding(4)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Info about \(topic.title)")
        .sheet(isPresented: $isPresented) {
            InfoTipDetailSheet(topic: topic)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }
}

private struct InfoTipDetailSheet: View {
    let topic: KairosInfoTopic
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ArcticGlassCard(cornerRadius: 18, accentBorder: ArcticGlassTheme.arcticCyan) {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("What It Does", systemImage: "sparkles")
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                    .foregroundStyle(ArcticGlassTheme.arcticCyan)
                                Text(topic.summary)
                                    .font(.system(size: 14))
                                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        ArcticGlassCard(cornerRadius: 18) {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("Why It Matters", systemImage: "shield.checkered")
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                    .foregroundStyle(ArcticGlassTheme.mintCall)
                                Text(topic.howItHelps)
                                    .font(.system(size: 14))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        ArcticGlassCard(cornerRadius: 18, accentBorder: ArcticGlassTheme.mintCall) {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("Recommended Setting", systemImage: "checkmark.seal.fill")
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                    .foregroundStyle(ArcticGlassTheme.mintCall)
                                Text(topic.recommendation)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle(topic.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Got It") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        .fontWeight(.bold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
