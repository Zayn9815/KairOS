import Foundation

public struct MacroNewsEvent: Sendable, Codable, Equatable, Identifiable {
    public var id: String { "\(currency)-\(title)-\(Int(timestamp))" }
    public let title: String
    public let currency: String
    public let impact: String
    public let timestamp: TimeInterval

    public var isHighImpact: Bool {
        impact.lowercased() == "high"
    }
}

public struct ReferenceQuote: Sendable, Equatable {
    public let symbol: String
    public let price: Double
    public let receivedMonotonicSec: Double
    public let source: String
}

/// External reference feeds client (Live market mode ONLY — NEVER applied to OTC):
/// - **Deriv Public WS** (`wss://api.derivws.com/trading/v1/options/ws/public`): keyless Live FX & XAUUSD
///   quotes for reference-priced Watchlist ticks and Live quote-anomaly cross-checking.
/// - **Binance Public BookTicker WS** (`wss://stream.binance.com:9443`): Live Crypto only
///   (never uses PAXGUSDT/XAUTUSDT for spot gold).
/// - **ForexFactory Weekly JSON**: 1-hour cached macro calendar in `Library/Caches/MacroNews/`
///   for `+/-15 min` High-Impact news blackouts on Live FX currencies.
public actor ExternalFeedsClient {
    public static let newsCacheTTLSeconds: TimeInterval = 3600.0
    public static let highImpactBlackoutSeconds: TimeInterval = 15.0 * 60.0
    public static let anomalyStallSeconds: Double = 3.0

    private let paths: RuntimeContainerPaths
    private var derivTask: URLSessionWebSocketTask?
    private var derivReceiveTask: Task<Void, Never>?
    private var subscribedDerivSymbols: Set<String> = []
    private var referenceQuotes: [String: ReferenceQuote] = [:]
    private var cachedNewsEvents: [MacroNewsEvent] = []
    private var lastNewsFetchEpoch: TimeInterval = 0
    private var onReferenceTick: (@Sendable (TickEvent) -> Void)?

    public init(paths: RuntimeContainerPaths) {
        self.paths = paths
    }

    public func setReferenceTickHandler(_ handler: @escaping @Sendable (TickEvent) -> Void) {
        self.onReferenceTick = handler
    }

    // MARK: - Deriv Public WS (Live FX + XAUUSD)

    public func syncLiveReferenceSubscriptions(symbols: [String]) {
        let liveFXSymbols = Set(
            symbols
                .filter { !$0.lowercased().contains("otc") }
                .compactMap { Self.derivSymbol(for: $0) }
        )

        if liveFXSymbols.isEmpty {
            disconnectAllStreams()
            return
        }

        if derivTask == nil {
            connectDerivPublicWS()
        }

        let toAdd = liveFXSymbols.subtracting(subscribedDerivSymbols)
        for derivSym in toAdd {
            subscribedDerivSymbols.insert(derivSym)
            let msg = "{\"ticks\":\"\(derivSym)\",\"subscribe\":1}"
            derivTask?.send(.string(msg)) { _ in }
        }
    }

    public func disconnectAllStreams() {
        derivReceiveTask?.cancel()
        derivReceiveTask = nil
        derivTask?.cancel(with: .normalClosure, reason: nil)
        derivTask = nil
        subscribedDerivSymbols.removeAll()
    }

    private func connectDerivPublicWS() {
        guard let url = URL(string: "wss://ws.derivws.com/websockets/v3?app_id=1089") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        self.derivTask = task
        task.resume()

        derivReceiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    if case .string(let text) = message {
                        await self?.handleDerivMessage(text)
                    }
                } catch {
                    break
                }
            }
        }
    }

    private func handleDerivMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tick = json["tick"] as? [String: Any],
              let rawSymbol = tick["symbol"] as? String,
              let quote = tick["quote"] as? Double,
              let epoch = tick["epoch"] as? Double
        else {
            return
        }

        let canonical = Self.canonicalSymbol(fromDeriv: rawSymbol)
        let nowMono = ServerClockSync.monotonicNowSeconds()
        referenceQuotes[canonical] = ReferenceQuote(
            symbol: canonical,
            price: quote,
            receivedMonotonicSec: nowMono,
            source: "Deriv"
        )

        let event = TickEvent(
            symbol: canonical,
            serverTimestamp: epoch,
            monotonicArrivalSec: nowMono,
            price: quote,
            source: .derivReference
        )
        onReferenceTick?(event)
    }

    // MARK: - Live Feed Anomaly Cross-Check (Live Only)

    /// Returns `true` if the Quotex Live price is consistent with the external reference quote
    /// (within `1.5 * atr1m` and reference feed not stalled > 3s). Returns `true` if no external
    /// reference is available so Live scanning degrades gracefully without false lockouts.
    public func passesLiveReferenceAnomalyCheck(
        symbol: String,
        quotexPrice: Double,
        atr1m: Double,
        nowMonotonicSec: Double = ServerClockSync.monotonicNowSeconds()
    ) -> Bool {
        let clean = Self.cleanCurrencyPair(symbol)
        guard let ref = referenceQuotes[clean], atr1m.isFinite, atr1m > 0 else {
            return true
        }
        if (nowMonotonicSec - ref.receivedMonotonicSec) > Self.anomalyStallSeconds {
            return true
        }
        return abs(quotexPrice - ref.price) <= (1.5 * atr1m)
    }

    public func latestReferenceQuote(for symbol: String) -> ReferenceQuote? {
        referenceQuotes[Self.cleanCurrencyPair(symbol)]
    }

    // MARK: - ForexFactory Macro News Blackout (Live Only, 1h Disk Cache)

    public func refreshMacroNewsIfNeeded(nowEpoch: TimeInterval = Date().timeIntervalSince1970) async {
        if !cachedNewsEvents.isEmpty && (nowEpoch - lastNewsFetchEpoch) < Self.newsCacheTTLSeconds {
            return
        }

        let cacheFile = paths.newsCacheDirectory.appendingPathComponent("ff_calendar_thisweek.json")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
           let modDate = attrs[.modificationDate] as? Date,
           (nowEpoch - modDate.timeIntervalSince1970) < Self.newsCacheTTLSeconds,
           let diskData = try? Data(contentsOf: cacheFile)
        {
            let parsed = Self.parseForexFactoryJSON(diskData)
            if !parsed.isEmpty {
                cachedNewsEvents = parsed
                lastNewsFetchEpoch = modDate.timeIntervalSince1970
                return
            }
        }

        guard let url = URL(string: "https://nfs.faireconomy.media/ff_calendar_thisweek.json") else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return
            }
            try? paths.ensureDirectoriesExist()
            try? data.write(to: cacheFile, options: .atomic)
            cachedNewsEvents = Self.parseForexFactoryJSON(data)
            lastNewsFetchEpoch = nowEpoch
        } catch {
            // Keep prior cache on transient network errors.
        }
    }

    /// Checks whether a Live symbol is within `+/-15 min` of a High-Impact ForexFactory event
    /// for either base or quote currency. Always returns `nil` for OTC instruments.
    public func activeHighImpactBlackout(
        for symbol: String,
        marketKind: MarketKind,
        at serverEpoch: TimeInterval
    ) -> MacroNewsEvent? {
        guard marketKind == .live else { return nil }
        let currencies = Self.currencies(in: symbol)
        guard !currencies.isEmpty else { return nil }

        return cachedNewsEvents.first { event in
            event.isHighImpact
                && currencies.contains(event.currency.uppercased())
                && abs(event.timestamp - serverEpoch) <= Self.highImpactBlackoutSeconds
        }
    }

    public func upcomingHighImpactEvents(withinHours hours: Double = 6.0, nowEpoch: TimeInterval = Date().timeIntervalSince1970) -> [MacroNewsEvent] {
        let upper = nowEpoch + hours * 3600.0
        return cachedNewsEvents
            .filter { $0.isHighImpact && $0.timestamp >= (nowEpoch - Self.highImpactBlackoutSeconds) && $0.timestamp <= upper }
            .sorted { $0.timestamp < $1.timestamp }
    }

    // MARK: - Helpers

    private static func parseForexFactoryJSON(_ data: Data) -> [MacroNewsEvent] {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()

        return raw.compactMap { item in
            guard let title = item["title"] as? String,
                  let country = item["country"] as? String,
                  let impact = item["impact"] as? String,
                  let dateStr = item["date"] as? String
            else {
                return nil
            }
            let date = iso.date(from: dateStr) ?? isoBasic.date(from: dateStr)
            guard let ts = date?.timeIntervalSince1970 else { return nil }
            return MacroNewsEvent(title: title, currency: country.uppercased(), impact: impact, timestamp: ts)
        }
    }

    public static func cleanCurrencyPair(_ symbol: String) -> String {
        symbol
            .uppercased()
            .replacingOccurrences(of: "_OTC", with: "")
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: " ", with: "")
    }

    public static func currencies(in symbol: String) -> Set<String> {
        let clean = cleanCurrencyPair(symbol)
        guard clean.count >= 6 else { return [] }
        let base = String(clean.prefix(3))
        let quote = String(clean.dropFirst(3).prefix(3))
        return [base, quote]
    }

    private static func derivSymbol(for quotexSymbol: String) -> String? {
        let clean = cleanCurrencyPair(quotexSymbol)
        let supported = [
            "EURUSD", "GBPUSD", "USDJPY", "USDCHF", "USDCAD", "AUDUSD", "NZDUSD",
            "EURGBP", "EURJPY", "GBPJPY", "AUDJPY", "EURCAD", "XAUUSD",
        ]
        guard supported.contains(clean) else { return nil }
        return "frx\(clean)"
    }

    private static func canonicalSymbol(fromDeriv deriv: String) -> String {
        if deriv.hasPrefix("frx") {
            return String(deriv.dropFirst(3))
        }
        return deriv
    }
}
