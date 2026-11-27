import LightweightCharts
import SwiftUI

/// Lazy, dismissible on-demand modal mounting `LightweightChartsIOS` (v5.2.0).
/// NEVER mounted simultaneously alongside the Split-Deck `WKWebView` to respect iOS RAM/GPU limits.
public struct ChartModalView: View {
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let marketDataStore: MarketDataStore
    public let thermalState: ProcessInfo.ThermalState

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTimeframe: Timeframe = .m1
    @State private var candles: [ClosedCandle] = []
    @State private var isLoading = true

    public init(
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        marketDataStore: MarketDataStore,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    ) {
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.marketDataStore = marketDataStore
        self.thermalState = thermalState
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)

                VStack(spacing: 12) {
                    Picker("Timeframe", selection: $selectedTimeframe) {
                        ForEach(Timeframe.allCases, id: \.self) { tf in
                            Text(tf.displayLabel).tag(tf)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    if isLoading {
                        Spacer()
                        ProgressView("Loading \(selectedTimeframe.displayLabel) candles...")
                            .tint(ArcticGlassTheme.arcticCyan)
                        Spacer()
                    } else if candles.isEmpty {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "chart.bar.xaxis")
                                .font(.system(size: 32))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                            Text("No stored \(selectedTimeframe.displayLabel) candles yet for \(displayName)")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                            Text("Keep \(displayName) selected in Focus or Watchlist mode so closed bars accumulate in market_candles.sqlite.")
                                .font(.system(size: 12))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 28)
                        }
                        Spacer()
                    } else {
                        LightweightCandlestickRepresentable(candles: candles)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(ArcticGlassTheme.specularHairlineGradient, lineWidth: 1)
                            )
                            .padding(.horizontal, 12)
                            .padding(.bottom, 12)

                        HStack {
                            Text("\(candles.count) closed bars • \(marketKind.displayLabel)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                            Spacer()
                            Text("Powered by TradingView Lightweight Charts")
                                .font(.system(size: 10))
                                .foregroundStyle(ArcticGlassTheme.textSecondary.opacity(0.8))
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                    }
                }
            }
            .navigationTitle(displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        .fontWeight(.semibold)
                }
            }
            .task(id: selectedTimeframe) {
                await loadCandles()
            }
        }
        .preferredColorScheme(.dark)
    }

    private func loadCandles() async {
        isLoading = true
        defer { isLoading = false }
        let loaded = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: selectedTimeframe, limit: 300)) ?? []
        self.candles = loaded
    }
}

private struct LightweightCandlestickRepresentable: UIViewRepresentable {
    let candles: [ClosedCandle]

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> LightweightCharts {
        let chart = LightweightCharts()
        chart.backgroundColor = UIColor(red: 5 / 255, green: 15 / 255, blue: 32 / 255, alpha: 1)
        let series = chart.addCandlestickSeries(options: nil)
        context.coordinator.series = series
        applyData(to: series)
        return chart
    }

    func updateUIView(_ uiView: LightweightCharts, context: Context) {
        if let series = context.coordinator.series {
            applyData(to: series)
        }
    }

    private func applyData(to series: CandlestickSeries) {
        let data = candles.map { bar in
            CandlestickData(
                time: .utc(timestamp: bar.openTime),
                open: bar.open,
                high: bar.high,
                low: bar.low,
                close: bar.close
            )
        }
        series.setData(data: data)
    }

    @MainActor
    final class Coordinator {
        var series: CandlestickSeries?
    }
}
