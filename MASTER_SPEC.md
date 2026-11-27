# Kairos — Master Engineering Prompt & Architecture Specification (v1.3)

## Official Identity & Overrides

- **Display Name & Brand Title**: Kairos (header wordmark: `KAIROS`)
- **Xcode Project, App Target, Scheme & IPA**: `Kairos`, `KairosApp.swift`, `Kairos-unsigned.ipa`
- **Permanent `CFBundleIdentifier`**: `com.kairos.signal.ios` (must never change across releases to preserve LiveContainer data persistence)
- **App Icon**: `Resources/Assets.xcassets/AppIcon.appiconset/` ("Arctic Glass & Sapphire", zero text, 1024x1024 sRGB opaque standard + iOS 18–26 Dark & Tinted variants), generated programmatically by `Scripts/generate_app_icon.swift`.
- **Binary-Size Policy**: Zero binary-size ceiling — reliability and mathematical/UI completeness take priority. Hard LiveContainer guardrails remain mandatory: statically linked SPM libraries only (zero nested `.framework`/`.dylib` deeper than one level under `Frameworks/`), zero iOS App Extensions (`PlugIns/` must not exist), and strict runtime RAM/thermal discipline.

## v1.3 Changes (Merged Inline)

- Added EWMA Volatility & Pin-Risk Kill-Switch (`VectorIndicators.swift`) blocking flat low-volatility regimes (bottom 25th percentile over 120 bars) and doji clusters (>= 3 of last 4 bars with body <= 20% of range).
- Added a causal 2-State Kalman Filter (`level`, `velocity`, `innovationZ`) + 50-bar Ornstein–Uhlenbeck AR(1) Half-Life Expiry Matcher (`RegimeClassifier.swift`) gating mean-reversion setups (`-1.0 < gamma < -0.10`, `halfLifeBars <= 6.0`) and matching desired expiry to runtime `verifiedExpirySlots`, while requiring HTF Kalman velocity alignment and hard-blocking counter-trend reversals in trending regimes.
- Added Late-Tick Slippage Cancel Guard (`ArmingStateMachine.swift`): cancels `NEXT_CANDLE` confirmation as `"Missed Entry — Skipped"` if `abs(currentPrice - armPrice) > 0.35 * sigma_ewma * armPrice`.
- Added `OTCCrowdTrapShield.swift` (OTC mode only): models exact B-book house skew (`safeSkew = (1 - b) / (1 + b)`), hard-blocks trades aligned with a > 70% retail sentiment herd, tightens OTC payout-compression override to >= 5 percentage points in 10 minutes (flooring `ToxicScore` at 75), and adds a `.000`/`.500` round-number pinning guard when `L5R > 0.25`.
- Added 4-Consecutive-Loss Quarantine in `ShadowSignalStore.swift` (shadow-only `coolingDown` until recovery exceeds `p_BE + 0.05` across at least 15 shadow trades), expanded diagnostic metadata on every signal card, added Day-1 Spike check `(g)` for OTC sentiment telemetry, and added a Prefix-Invariance Anti-Lookahead Unit Test to `QuantMathTests.swift`.

## 1. Locked Architectural Decisions

- **Platform & Packaging**: Native Swift 6 + SwiftUI targeting iOS 17.0–26.x, built PC-free on GitHub Actions (`macos-26`) via XcodeGen into a single-target unsigned `.ipa` (`Kairos-unsigned.ipa`) for SideStore / LiveContainer. Statically link `GRDB.swift` (v7.x, product `GRDB`) and `LightweightChartsIOS` (v5.2.0 embedding JS v5.1.0, product `LightweightCharts`) via SPM. Zero nested dynamic frameworks, zero App Extensions, and permanently pinned `CFBundleIdentifier` (`com.kairos.signal.ios`).
- **Selected-Pair Scan Mode**:
  - **Focus Mode (Default, `maxScanPairs = 1`)**: Scans only the single pair currently displayed in the Quotex `WKWebView` chart. Emits zero outbound WebSocket frames; `QuotexSocketActor` stays `.idle`.
  - **Pinned Watchlist (Optional, default 3, max 5)**: Persisted in `market_candles.sqlite` (`scan_selection` table). Active page pairs use passive sniffer; other Live pairs use Deriv Public WS (`"reference-priced"` badge, Live only); other OTC pairs stay parked unless Day-1 spike proves market-data-only outbound subscriptions safe and user opts into `enableExperimentalMarketDataSubscriptions`. Never emit order, stake, or purchase frames.
- **Strict Live vs. OTC Engine Separation**:
  - `MarketKind.live`: Enables ForexFactory macro news blackouts, Deriv/OANDA reference anomaly checks, UTC session classification, and lookahead-safe 30m/1h structural filtering.
  - `MarketKind.otc`: Hard-disables macro news blackouts, institutional SMC/ICT order-block/FVG rules, and volume-weighted microstructure features. Runs exclusively on statistical price-action dynamics, regime classification, `OTCToxicPairRadar`, `OTCCrowdTrapShield`, and fast statistical decay quarantine.
- **Primary Execution Mode**: Split-Deck first (76–88 pt Arctic Glass HUD pinned above a single persistent Quotex `WKWebView`), floating PiP second (best-effort monitoring for 30m/1h setups).
- **Single-Socket Mutual Exclusion**: In foreground (default), `QuotexSocketActor` stays `.idle`. Background relay is an opt-in experimental toggle (off by default).
- **4 Physically Isolated SQLite Pools** under `Library/Application Support/Database/`:
  - `market_candles.sqlite`: Closed candles, live payout captures, tap-lag checkpoints (`priceAtT0..T20`), `scan_selection`, `protocol_config`, and `app_meta`.
  - `shadow_signals.sqlite`: Account-agnostic (zero `is_demo` column) grading store, repaint rate tracking, fast quarantine state, pooled Holm–Bonferroni FWER calculations, and 3-stage promotion states.
  - `ledger_real.sqlite`: `CHECK (is_demo = 0)` + Swift phantom type `RealMode`.
  - `ledger_demo.sqlite`: `CHECK (is_demo = 1)` + Swift phantom type `DemoMode`.
- **Strictly Non-Auto-Trading Boundary**: Never synthesize clicks on Call/Put buttons, never edit stake inputs, and never inject or mutate outbound order, stake, or purchase WebSocket frames.

## 2. Atomic Execution Roadmap

- **Milestone 0 + Slice 1**: Skeleton, CI/CD (`macos-26` + LiveContainer audit gate), 4-pool GRDB 7 storage, Section 9 contracts, Arctic Glass & Sapphire theme, programmatic AppIcon, First-Run Disclosure, Signing Reminder, minimal passive `WebSocketSniffer.js`, and `ProtocolInspectorDrawer` (Day-1 Spike `(a)`–`(g)`).
- **Slice 2**: Split-Deck WebView (`QuotexBridgeController`, `SplitDeckView`), Selected-Pair Scanner UI, `QuotexFrameParser`, `TelemetryHealthMonitor`, `AssetSwitchHelper.js`, `QuotexSocketActor`, `DeepHistoryPaginator`, `ServerClockSync`, `BinaryExpiryCalculator`, `ExternalFeedsClient`, `SettingsView`.
- **Slice 3**: Quant Math (`VectorIndicators`, `RegimeClassifier`, `StatisticalCalibration`), `CandleAggregator`, `LiveStrategyEngine`, `OTCStrategyEngine`, `IntrabarEvaluator`, `OTCToxicPairRadar`, `OTCCrowdTrapShield`, `ExposureCorrelationGuard`, `ArmingStateMachine`, `SignalOrchestrator`, and Slice 3 unit tests.
- **Slice 4**: `LockoutAnchor`, `SessionRiskGuard`, `WalkForwardEngine`, `BlockBootstrapSimulator`, `ChartModalView`, `StrategyLabView`, `LedgerRiskView`, and Slice 4 unit tests.
- **Slice 5**: `PiPHUDCoordinator`, `HUDGraphicsRenderer`, `AudioLifecycleCoordinator`, `AlertFeedbackEngine`, `ThermalBudgetMonitor`, `BackupExportService`.

## 3. Day-1 iPhone Protocol Spike Checklist (Demo Account in LiveContainer)

Verify live before Slice 2:
- `(a)` Whether the Quotex page streams ticks for non-chart pairs.
- `(b)` Whether market-data-only outbound frames (`instruments/update`, `history/load`) are safe with zero session eviction.
- `(c)` Whether a chart-pair change appears in `settings/apply` or another passive frame.
- `(d)` Which exact expiry slots exist in `TIME` mode (`s60`/`s120`/`s180`/`s300`/`s600`/`s900`/`s1800`/`s3600`).
- `(e)` The 30m/1h `history/load` pagination constants.
- `(f)` The exact `instruments/list` `i[5]` (`payment`) and `i[18]` (`turbo_payment`) column indices.
- `(g)` Whether passive `depth` frames or UI DOM carry real-time trader CALL/PUT sentiment percentages on OTC pairs.
