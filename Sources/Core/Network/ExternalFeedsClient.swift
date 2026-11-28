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

/// External reference feeds & live-only instant history backfill client.
///
/// HARD OTC FIREWALL:
/// - NEVER applied to OTC instruments (`marketKind == .otc`, `_otc`, `.otc`, `(otc)`).
/// - All OTC requests are immediately rejected with zero network calls.
///
/// Live-only sources:
/// - **Deriv Public WS** (`wss://ws.derivws.com/websockets/v3?app_id=1089`): keyless Live FX & Metals
///   quotes and `ticks_history` instant candle backfill.
/// - **Binance Spot REST** (`data-api.binance.vision` with `api.binance.us` fallback): Live Crypto
///   klines instant candle backfill respecting `X-MBX-USED-WEIGHT-1M` and HTTP 429 `Retry-After`.
/// - **ForexFactory Weekly JSON**: 1-hour cached macro calendar in `Library/Caches/MacroNews/`
///   for `+/-15 min` High-Impact news blackouts on Live FX currencies.
public actor ExternalFeedsClient {
    public static let newsCacheTTLSeconds: TimeInterval = 3600.0
    public static let highImpactBlackoutSeconds: TimeInterval = 15.0 * 60.0
    public static let anomalyStallSeconds: Double = 3.0

    private static let derivAllowedGranularities: Set<Int> = [
        60, 120, 180, 300, 600, 900, 1800, 3600, 7200, 14400, 28800, 86400,
    ]

    private static let binanceSupportedCryptoBases: Set<String> = [
        "BTC", "ETH", "SOL", "XRP", "LTC", "BNB", "DOGE", "ADA",
        "AVAX", "DOT", "MATIC", "LINK", "TRX", "SHIB", "ATOM", "NEAR",
        "BCH", "ETC", "APT", "ARB", "OP", "SUI", "TON",
    ]

    private let paths: RuntimeContainerPaths
    private var derivTask: URLSessionWebSocketTask?
    private var derivReceiveTask: Task<Void, Never>?
    private var derivKeepaliveTask: Task<Void, Never>?
    private var derivReconnectAttempt: Int = 0
    private var subscribedDerivSymbols: Set<String> = []
    private var referenceQuotes: [String: ReferenceQuote] = [:]
    private var cachedNewsEvents: [MacroNewsEvent] = []
    private var lastNewsFetchEpoch: TimeInterval = 0
    private var binanceBackoffUntilEpoch: TimeInterval = 0
    private var onReferenceTick: (@Sendable (TickEvent) -> Void)?

    public init(paths: RuntimeContainerPaths) {
        self.paths = paths
    }

    public func setReferenceTickHandler(_ handler: @escaping @Sendable (TickEvent) -> Void) {
        self.onReferenceTick = handler
    }

    // MARK: - Hard OTC Firewall

    public static func isOTCSymbol(_ symbol: String, marketKind: MarketKind? = nil) -> Bool {
        if marketKind == .otc { return true }
        let lower = symbol.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("_otc")
            || lower.contains(".otc")
            || lower.contains("(otc)")
            || lower.hasSuffix(" otc")
            || lower == "otc"
    }

    // MARK: - Deriv Public WS (Live FX + Metals)

    public func syncLiveReferenceSubscriptions(symbols: [String]) {
        let liveFXSymbols = Set(
            symbols
                .filter { !Self.isOTCSymbol($0) }
                .compactMap { Self.derivSymbol(for: $0) }
        )

        if liveFXSymbols.isEmpty {
            disconnectAllStreams()
            return
        }

        if derivTask == nil {
            derivReconnectAttempt = 0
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
        derivKeepaliveTask?.cancel()
        derivKeepaliveTask = nil
        derivReceiveTask?.cancel()
        derivReceiveTask = nil
        derivTask?.cancel(with: .normalClosure, reason: nil)
        derivTask = nil
        derivReconnectAttempt = 0
        subscribedDerivSymbols.removeAll()
    }

    private func connectDerivPublicWS() {
        derivKeepaliveTask?.cancel()
        derivReceiveTask?.cancel()
        derivTask?.cancel(with: .goingAway, reason: nil)

        guard let url = URL(string: "wss://ws.derivws.com/websockets/v3?app_id=1089") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        self.derivTask = task
        task.resume()

        // Resubscribe tracked Live symbols on reconnect
        for derivSym in subscribedDerivSymbols {
            let msg = "{\"ticks\":\"\(derivSym)\",\"subscribe\":1}"
            task.send(.string(msg)) { _ in }
        }

        // Periodic {"ping":1} keepalive every 25s
        derivKeepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                if Task.isCancelled { break }
                await self?.sendDerivPing()
            }
        }

        derivReceiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    if case .string(let text) = message {
                        await self?.handleDerivMessage(text)
                    }
                } catch {
                    if !Task.isCancelled {
                        await self?.handleDerivDisconnect()
                    }
                    break
                }
            }
        }
    }

    private func sendDerivPing() {
        guard let task = derivTask else { return }
        task.send(.string("{\"ping\":1}")) { _ in }
    }

    private func handleDerivDisconnect() async {
        derivKeepaliveTask?.cancel()
        derivKeepaliveTask = nil
        derivTask?.cancel(with: .goingAway, reason: nil)
        derivTask = nil

        guard !subscribedDerivSymbols.isEmpty else { return }
        derivReconnectAttempt += 1
        guard derivReconnectAttempt <= 5 else { return }

        let delaySec = min(30.0, pow(2.0, Double(derivReconnectAttempt - 1)))
        try? await Task.sleep(for: .seconds(delaySec))
        guard !Task.isCancelled, !subscribedDerivSymbols.isEmpty, derivTask == nil else { return }
        connectDerivPublicWS()
    }

    private func handleDerivMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return
        }
        // Reset backoff on any healthy message (including pong/tick)
        derivReconnectAttempt = 0

        guard let tick = json["tick"] as? [String: Any],
              let rawSymbol = tick["symbol"] as? String,
              let quote = tick["quote"] as? Double,
              let epoch = tick["epoch"] as? Double,
              quote.isFinite, quote > 0, epoch.isFinite, epoch > 0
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

    // MARK: - Live-Only Instant History Backfill (Binance Spot REST / Deriv WS)

    /// Fetches up to `limit` (default 200) closed candles for Live pairs only.
    /// Hard OTC Firewall: immediately returns `[]` with zero network calls for any OTC symbol.
    public func fetchLiveHistoryBackfill(
        symbol: String,
        marketKind: MarketKind,
        timeframe: Timeframe,
        limit: Int = 200
    ) async -> [ClosedCandle] {
        guard !Self.isOTCSymbol(symbol, marketKind: marketKind) else {
            return []
        }
        let cappedLimit = max(1, min(200, limit))
        let clean = Self.cleanCurrencyPair(symbol)

        if let binanceSym = Self.binanceSymbol(for: clean),
           let interval = Self.binanceInterval(for: timeframe)
        {
            return await fetchBinanceKlines(
                originalSymbol: symbol,
                binanceSymbol: binanceSym,
                timeframe: timeframe,
                interval: interval,
                limit: cappedLimit
            )
        }

        if let derivSym = Self.derivSymbol(for: clean),
           Self.derivAllowedGranularities.contains(timeframe.rawValue)
        {
            return await fetchDerivCandles(
                originalSymbol: symbol,
                derivSymbol: derivSym,
                timeframe: timeframe,
                limit: cappedLimit
            )
        }

        return []
    }

    private func fetchBinanceKlines(
        originalSymbol: String,
        binanceSymbol: String,
        timeframe: Timeframe,
        interval: String,
        limit: Int
    ) async -> [ClosedCandle] {
        let nowEpoch = Date().timeIntervalSince1970
        guard nowEpoch >= binanceBackoffUntilEpoch else { return [] }

        let requestCount = min(201, limit + 1)
        let endpoints = [
            "https://data-api.binance.vision/api/v3/klines?symbol=\(binanceSymbol)&interval=\(interval)&limit=\(requestCount)",
            "https://api.binance.us/api/v3/klines?symbol=\(binanceSymbol)&interval=\(interval)&limit=\(requestCount)",
        ]

        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 8.0

            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else { continue }

                if let weightStr = http.value(forHTTPHeaderField: "X-MBX-USED-WEIGHT-1M"),
                   let weight = Int(weightStr), weight >= 1000
                {
                    binanceBackoffUntilEpoch = Date().timeIntervalSince1970 + 15.0
                }

                if http.statusCode == 429 {
                    let retrySec = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 30.0
                    binanceBackoffUntilEpoch = Date().timeIntervalSince1970 + max(5.0, min(120.0, retrySec))
                    return []
                }

                if http.statusCode == 451 || http.statusCode == 403 {
                    // Try fallback endpoint (binance.us)
                    continue
                }

                guard (200...299).contains(http.statusCode) else { continue }

                guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else {
                    continue
                }

                let nowMs = Date().timeIntervalSince1970 * 1000.0
                let periodSec = Double(timeframe.rawValue)
                var candles: [ClosedCandle] = []
                candles.reserveCapacity(rows.count)

                for row in rows {
                    guard row.count >= 7,
                          let openMs = Self.asDouble(row[0]),
                          let open = Self.asDouble(row[1]),
                          let high = Self.asDouble(row[2]),
                          let low = Self.asDouble(row[3]),
                          let close = Self.asDouble(row[4]),
                          let closeMs = Self.asDouble(row[6]),
                          openMs.isFinite, closeMs.isFinite,
                          open.isFinite, high.isFinite, low.isFinite, close.isFinite,
                          open > 0, high > 0, low > 0, close > 0
                    else { continue }

                    // Drop trailing unclosed kline
                    let openSec = openMs / 1000.0
                    if closeMs > nowMs || (openSec + periodSec) > (nowMs / 1000.0) {
                        continue
                    }

                    candles.append(
                        ClosedCandle(
                            symbol: originalSymbol,
                            timeframe: timeframe,
                            openTime: floor(openSec),
                            open: open,
                            high: max(open, close, high, low),
                            low: min(open, close, high, low),
                            close: close,
                            payoutPct: nil,
                            payoutSource: .syntheticFallback
                        )
                    )
                }

                if !candles.isEmpty {
                    return Array(candles.suffix(limit))
                }
            } catch {
                continue
            }
        }
        return []
    }

    private func fetchDerivCandles(
        originalSymbol: String,
        derivSymbol: String,
        timeframe: Timeframe,
        limit: Int
    ) async -> [ClosedCandle] {
        guard let url = URL(string: "wss://ws.derivws.com/websockets/v3?app_id=1089") else {
            return []
        }
        let wsTask = URLSession.shared.webSocketTask(with: url)
        wsTask.resume()
        defer { wsTask.cancel(with: .normalClosure, reason: nil) }

        let requestCount = min(201, limit + 1)
        let payload = "{\"ticks_history\":\"\(derivSymbol)\",\"style\":\"candles\",\"count\":\(requestCount),\"end\":\"latest\",\"adjust_start_time\":1,\"granularity\":\(timeframe.rawValue)}"

        do {
            try await wsTask.send(.string(payload))
            let text: String? = try await withThrowingTaskGroup(of: String?.self) { group in
                group.addTask {
                    let msg = try await wsTask.receive()
                    if case .string(let s) = msg { return s }
                    return nil
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(6))
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }

            guard let text,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawCandles = json["candles"] as? [[String: Any]]
            else {
                return []
            }

            let nowSec = Date().timeIntervalSince1970
            let periodSec = Double(timeframe.rawValue)
            var candles: [ClosedCandle] = []
            candles.reserveCapacity(rawCandles.count)

            for item in rawCandles {
                guard let epoch = Self.asDouble(item["epoch"]),
                      let open = Self.asDouble(item["open"]),
                      let high = Self.asDouble(item["high"]),
                      let low = Self.asDouble(item["low"]),
                      let close = Self.asDouble(item["close"]),
                      epoch.isFinite, epoch > 0,
                      open.isFinite, high.isFinite, low.isFinite, close.isFinite,
                      open > 0, high > 0, low > 0, close > 0
                else { continue }

                // Drop trailing unclosed candle
                guard epoch + periodSec <= nowSec else { continue }

                candles.append(
                    ClosedCandle(
                        symbol: originalSymbol,
                        timeframe: timeframe,
                        openTime: floor(epoch),
                        open: open,
                        high: max(open, close, high, low),
                        low: min(open, close, high, low),
                        close: close,
                        payoutPct: nil,
                        payoutSource: .syntheticFallback
                    )
                )
            }
            return Array(candles.suffix(limit))
        } catch {
            return []
        }
    }

    // MARK: - Live Feed Anomaly Cross-Check (Live Only)

    /// Returns `true` if the Quotex Live price is consistent with the external reference quote
    /// (within `1.5 * atr1m` and reference feed not stalled > 3s). Immediately returns `true`
    /// with zero network/cache lookups for any OTC symbol.
    public func passesLiveReferenceAnomalyCheck(
        symbol: String,
        quotexPrice: Double,
        atr1m: Double,
        nowMonotonicSec: Double = ServerClockSync.monotonicNowSeconds()
    ) -> Bool {
        guard !Self.isOTCSymbol(symbol) else { return true }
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
        guard !Self.isOTCSymbol(symbol) else { return nil }
        return referenceQuotes[Self.cleanCurrencyPair(symbol)]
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
        guard !Self.isOTCSymbol(symbol, marketKind: marketKind) else { return nil }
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
            .replacingOccurrences(of: ".OTC", with: "")
            .replacingOccurrences(of: "(OTC)", with: "")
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

    private static func binanceSymbol(for cleanSymbol: String) -> String? {
        if cleanSymbol.hasSuffix("USDT") {
            let base = String(cleanSymbol.dropLast(4))
            return binanceSupportedCryptoBases.contains(base) ? "\(base)USDT" : nil
        }
        if cleanSymbol.hasSuffix("USD") {
            let base = String(cleanSymbol.dropLast(3))
            return binanceSupportedCryptoBases.contains(base) ? "\(base)USDT" : nil
        }
        return nil
    }

    private static func binanceInterval(for timeframe: Timeframe) -> String? {
        switch timeframe {
        case .m1: return "1m"
        case .m3: return "3m"
        case .m5: return "5m"
        case .m30: return "30m"
        case .h1: return "1h"
        case .s5, .s30, .m2, .m10: return nil
        }
    }

    private static func derivSymbol(for quotexSymbol: String) -> String? {
        guard !isOTCSymbol(quotexSymbol) else { return nil }
        let clean = cleanCurrencyPair(quotexSymbol)
        if clean == "XAUUSD" || clean == "XAGUSD" {
            return "frx\(clean)"
        }
        let supportedFX: Set<String> = [
            "EURUSD", "GBPUSD", "USDJPY", "USDCHF", "USDCAD", "AUDUSD", "NZDUSD",
            "EURGBP", "EURJPY", "GBPJPY", "AUDJPY", "EURCAD", "EURAUD", "EURCHF",
            "GBPAUD", "GBPCAD", "GBPCHF", "AUDCAD", "AUDCHF", "AUDNZD", "CADJPY",
            "CHFJPY", "NZDJPY", "EURNZD", "GBPNZD",
        ]
        guard supportedFX.contains(clean) else { return nil }
        return "frx\(clean)"
    }

    private static func canonicalSymbol(fromDeriv deriv: String) -> String {
        if deriv.hasPrefix("frx") {
            return String(deriv.dropFirst(3))
        }
        return deriv
    }

    private static func asDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }
}
