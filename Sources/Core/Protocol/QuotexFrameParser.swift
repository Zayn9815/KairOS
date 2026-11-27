import Foundation

/// Stateful Engine.IO v3 / Socket.IO binary-framed parser for passive Quotex WebSocket telemetry.
///
/// Key invariants verified from live Quotex traffic:
/// - `451-["event",{"_placeholder":true,"num":0}]` pushes `"event"` onto a deterministic FIFO queue
///   so the immediately following binary WebSocket frame (stripping leading `0x04` marker if present)
///   binds cleanly to that event.
/// - `quotes/stream`: `[["ATOUSD_otc", 1795795414.098, 1.2465], ...]`
/// - `depth/change` / `depth`: `[["ATOUSD_otc", 3]]` (0..100 integer or 0..1 fraction -> 0.0...1.0 CALL share)
/// - `instruments/list`: validates structural integrity using hot-editable `ProtocolConfig` column indices.
public actor QuotexFrameParser {
    private var pendingBinaryEvents: [String] = []
    private var config: ProtocolConfig
    private var lastPingSentMonotonicSec: Double?

    public init(config: ProtocolConfig = .default) {
        self.config = config
    }

    public func updateConfig(_ newConfig: ProtocolConfig) {
        self.config = newConfig
    }

    public func resetQueue() {
        pendingBinaryEvents.removeAll(keepingCapacity: true)
    }

    public func notePingSent(at monotonicSec: Double) {
        lastPingSentMonotonicSec = monotonicSec
    }

    // MARK: - Text Frame Ingestion

    public func parseTextFrame(_ text: String, monotonicArrivalSec: Double) -> [QXPassiveEvent] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Engine.IO pong ("3")
        if trimmed == "3" {
            if let sent = lastPingSentMonotonicSec {
                let rtt = max(0.0, monotonicArrivalSec - sent)
                lastPingSentMonotonicSec = nil
                return [.engineIOPong(rttSeconds: rtt)]
            }
            return []
        }

        // Socket.IO binary header: 451-["eventName",{"_placeholder":true,"num":0}]
        if trimmed.hasPrefix("451-") {
            if let eventName = Self.extractBinaryHeaderEventName(from: trimmed) {
                pendingBinaryEvents.append(eventName)
                if pendingBinaryEvents.count > 64 {
                    pendingBinaryEvents.removeFirst(pendingBinaryEvents.count - 64)
                }
            }
            return []
        }

        // Socket.IO standard JSON event: 42["eventName", payload...]
        if trimmed.hasPrefix("42") {
            let jsonSlice = String(trimmed.dropFirst(2))
            guard let data = jsonSlice.data(using: .utf8),
                  let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let eventName = array.first as? String
            else {
                return []
            }
            let payload: Any? = array.count > 1 ? array[1] : nil
            return dispatchEvent(name: eventName, payload: payload, monotonicArrivalSec: monotonicArrivalSec)
        }

        return []
    }

    // MARK: - Binary Frame Ingestion (FIFO 451- Binding)

    public func parseBinaryFrame(_ rawData: Data, monotonicArrivalSec: Double) -> [QXPassiveEvent] {
        guard !pendingBinaryEvents.isEmpty else {
            return []
        }
        let eventName = pendingBinaryEvents.removeFirst()

        // Strip Socket.IO leading 0x04 binary attachment marker if present
        let jsonData: Data
        if let first = rawData.first, first == 0x04 {
            jsonData = rawData.dropFirst()
        } else {
            jsonData = rawData
        }

        guard let parsed = try? JSONSerialization.jsonObject(with: jsonData) else {
            return [.parseAnomaly(eventName: eventName, detail: "Binary payload is not valid JSON (\(rawData.count) bytes)")]
        }

        return dispatchEvent(name: eventName, payload: parsed, monotonicArrivalSec: monotonicArrivalSec)
    }

    public func parseBinaryBase64(_ base64: String, monotonicArrivalSec: Double) -> [QXPassiveEvent] {
        guard let data = Data(base64Encoded: base64) else {
            return [.parseAnomaly(eventName: "binary_base64", detail: "Invalid base64 binary frame")]
        }
        return parseBinaryFrame(data, monotonicArrivalSec: monotonicArrivalSec)
    }

    // MARK: - Event Dispatch

    private func dispatchEvent(name: String, payload: Any?, monotonicArrivalSec: Double) -> [QXPassiveEvent] {
        let lower = name.lowercased()

        switch lower {
        case "quotes/stream", "quotes/update", "tick":
            return parseQuotesStream(payload, monotonicArrivalSec: monotonicArrivalSec)

        case "depth/change", "depth", "sentiment/update", "traders/mood":
            return parseDepthSentiment(payload)

        case "instruments/list", "instruments/update":
            return parseInstrumentsList(payload, eventName: name)

        case "settings/apply", "settings/list":
            return parseSettingsApply(payload)

        case "s_authorization", "authorization", "authorization/reject":
            return parseAuthorization(name: lower, payload: payload)

        case "balance", "balance/update", "profile/balance":
            return parseBalance(payload)

        case "history/load", "history/list", "history/list/v2":
            return parseHistoryChunk(payload)

        case "orders/opened", "orders/open", "order/opened":
            return parseOrderOpened(payload)

        case "orders/close", "orders/closed", "order/close", "orders/result":
            return parseOrderClosed(payload)

        default:
            return []
        }
    }

    // MARK: - Specific Event Decoders

    private func parseQuotesStream(_ payload: Any?, monotonicArrivalSec: Double) -> [QXPassiveEvent] {
        var events: [QXPassiveEvent] = []

        func parseTuple(_ item: [Any]) {
            guard item.count >= 3,
                  let symbol = item[0] as? String,
                  let ts = Self.asDouble(item[1]),
                  let price = Self.asDouble(item[2]),
                  price.isFinite, price > 0, ts.isFinite, ts > 0
            else {
                return
            }
            let normalizedTS = ts > 1e12 ? ts / 1000.0 : ts
            events.append(
                .tick(
                    TickEvent(
                        symbol: symbol,
                        serverTimestamp: normalizedTS,
                        monotonicArrivalSec: monotonicArrivalSec,
                        price: price,
                        source: .sniffer
                    )
                )
            )
        }

        if let outer = payload as? [[Any]] {
            for row in outer { parseTuple(row) }
        } else if let tuple = payload as? [Any] {
            if let nested = tuple.first as? [Any] {
                for row in tuple {
                    if let arr = row as? [Any] { parseTuple(arr) }
                }
                _ = nested
            } else {
                parseTuple(tuple)
            }
        }
        return events
    }

    private func parseDepthSentiment(_ payload: Any?) -> [QXPassiveEvent] {
        var events: [QXPassiveEvent] = []

        func appendRatio(symbol: String, rawValue: Double) {
            guard rawValue.isFinite else { return }
            let ratio: Double
            if rawValue > 1.0 {
                ratio = max(0.0, min(1.0, rawValue / 100.0))
            } else {
                ratio = max(0.0, min(1.0, rawValue))
            }
            events.append(.depthSentimentUpdated(symbol: symbol, callRatio: ratio))
        }

        // Format verified from live iPhone capture: [["ATOUSD_otc", 3]]
        if let rows = payload as? [[Any]] {
            for row in rows {
                if row.count >= 2, let symbol = row[0] as? String, let val = Self.asDouble(row[1]) {
                    appendRatio(symbol: symbol, rawValue: val)
                }
            }
        } else if let tuple = payload as? [Any], tuple.count >= 2 {
            if let symbol = tuple[0] as? String, let val = Self.asDouble(tuple[1]) {
                appendRatio(symbol: symbol, rawValue: val)
            } else {
                for item in tuple {
                    if let arr = item as? [Any], arr.count >= 2,
                       let symbol = arr[0] as? String, let val = Self.asDouble(arr[1])
                    {
                        appendRatio(symbol: symbol, rawValue: val)
                    }
                }
            }
        } else if let dict = payload as? [String: Any] {
            if let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String),
               let raw = Self.asDouble(dict["call"] ?? dict["buy"] ?? dict["sentiment"] ?? dict["percent"])
            {
                appendRatio(symbol: symbol, rawValue: raw)
            }
        }

        return events
    }

    private func parseInstrumentsList(_ payload: Any?, eventName: String) -> [QXPassiveEvent] {
        let rows: [[Any]]
        if let direct = payload as? [[Any]] {
            rows = direct
        } else if let wrapped = payload as? [Any], let nested = wrapped.first as? [[Any]] {
            rows = nested
        } else if let dict = payload as? [String: Any], let nested = dict["data"] as? [[Any]] {
            rows = nested
        } else {
            return [.parseAnomaly(eventName: eventName, detail: "instruments/list payload is not a 2D array")]
        }

        guard !rows.isEmpty else {
            return [.parseAnomaly(eventName: eventName, detail: "instruments/list is empty")]
        }

        let now = Date().timeIntervalSince1970
        var instruments: [InstrumentInfo] = []
        instruments.reserveCapacity(rows.count)
        var structuralErrors = 0

        for row in rows {
            let maxNeeded = max(
                config.colSymbol,
                config.colDisplayName,
                config.colStandardPayout,
                config.colIsOpen,
                config.colTurboPayout
            )
            guard row.count > maxNeeded else {
                structuralErrors += 1
                continue
            }

            let numericID = Self.asInt(row[0]) ?? 0
            guard let symbol = row[config.colSymbol] as? String, !symbol.isEmpty else {
                structuralErrors += 1
                continue
            }
            let displayName = (row[config.colDisplayName] as? String) ?? symbol
            guard let isOpen = Self.asBool(row[config.colIsOpen]) else {
                structuralErrors += 1
                continue
            }
            let standardPayout = Self.asDouble(row[config.colStandardPayout]) ?? -1.0
            let turboPayout = Self.asDouble(row[config.colTurboPayout]) ?? standardPayout

            // Validate payout range 1.0...100.0 (closed instruments may occasionally report 0)
            let payoutValid = (!isOpen && (standardPayout == 0 || turboPayout == 0))
                || ((1.0...100.0).contains(standardPayout) && (1.0...100.0).contains(turboPayout))
            guard payoutValid else {
                structuralErrors += 1
                continue
            }

            let isOTC = symbol.lowercased().contains("_otc")
                || displayName.lowercased().contains("otc")
            instruments.append(
                InstrumentInfo(
                    numericID: numericID,
                    symbol: symbol,
                    displayName: displayName,
                    marketKind: isOTC ? .otc : .live,
                    isOpen: isOpen,
                    standardPayoutPct: standardPayout,
                    turboPayoutPct: turboPayout,
                    updatedAt: now
                )
            )
        }

        if instruments.isEmpty || structuralErrors > (rows.count / 2) {
            return [
                .parseAnomaly(
                    eventName: "instruments/list",
                    detail: "Structural validation failed: \(instruments.count) valid, \(structuralErrors) malformed rows."
                ),
            ]
        }

        return [.instrumentsList(instruments)]
    }

    private func parseSettingsApply(_ payload: Any?) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        var events: [QXPassiveEvent] = []

        let symbol = (dict["asset"] as? String)
            ?? (dict["symbol"] as? String)
            ?? (dict["activeAsset"] as? String)
        if let symbol, !symbol.isEmpty {
            events.append(.activeChartSymbolChanged(symbol: symbol))
        }

        let expiryTS = Self.asDouble(dict["time"] ?? dict["expiration"] ?? dict["closeTime"]) ?? 0
        let duration = Self.asInt(dict["duration"] ?? dict["period"] ?? dict["timer"])
        let modeRaw = (dict["mode"] as? String ?? dict["expiryMode"] as? String ?? "time").lowercased()
        let expiryMode: ExpiryMode = modeRaw.contains("timer") ? .timer : .time

        if let symbol, (expiryTS > 0 || duration != nil) {
            let normalizedTS = expiryTS > 1e12 ? expiryTS / 1000.0 : expiryTS
            events.append(
                .uiSettingsApplied(
                    symbol: symbol,
                    expiryTimestamp: normalizedTS,
                    expiryMode: expiryMode,
                    durationSeconds: duration
                )
            )
        }
        return events
    }

    private func parseAuthorization(name: String, payload: Any?) -> [QXPassiveEvent] {
        if name.contains("reject") {
            return [.authRejected]
        }
        guard let dict = payload as? [String: Any] else { return [] }
        let ssid = (dict["session"] as? String) ?? (dict["ssid"] as? String) ?? ""
        let isDemo = Self.asBool(dict["isDemo"]) ?? (Self.asInt(dict["isDemo"]) != 0)
        return [.authenticated(ssid: ssid, isDemo: isDemo)]
    }

    private func parseBalance(_ payload: Any?) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        let live = Self.asDouble(dict["liveBalance"] ?? dict["realBalance"] ?? dict["live"]) ?? 0
        let demo = Self.asDouble(dict["demoBalance"] ?? dict["demo"]) ?? 0
        let isDemo = Self.asBool(dict["isDemo"]) ?? (dict["accountType"] as? String == "demo")
        return [.balanceUpdated(liveBalance: live, demoBalance: demo, isDemoActive: isDemo)]
    }

    private func parseHistoryChunk(_ payload: Any?) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        guard let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String), !symbol.isEmpty else {
            return []
        }
        let periodSec = Self.asInt(dict["period"] ?? dict["timeframe"]) ?? 60
        let timeframe = Timeframe(rawValue: periodSec) ?? .m1
        let index = Int64(Self.asDouble(dict["index"]) ?? 0)

        let rawBars = (dict["candles"] as? [Any])
            ?? (dict["history"] as? [Any])
            ?? (dict["data"] as? [Any])
            ?? []

        let nowEpoch = Date().timeIntervalSince1970
        var candles: [ClosedCandle] = []
        candles.reserveCapacity(rawBars.count)

        for entry in rawBars {
            if let arr = entry as? [Any], arr.count >= 5,
               let ts = Self.asDouble(arr[0]),
               let open = Self.asDouble(arr[1]),
               let close = Self.asDouble(arr[2]),
               let high = Self.asDouble(arr[3]),
               let low = Self.asDouble(arr[4])
            {
                let normTS = ts > 1e12 ? ts / 1000.0 : ts
                // Only persist strictly closed bars
                guard normTS + Double(timeframe.rawValue) <= nowEpoch + 1.0 else { continue }
                let realHigh = max(open, close, high, low)
                let realLow = min(open, close, high, low)
                candles.append(
                    ClosedCandle(
                        symbol: symbol,
                        timeframe: timeframe,
                        openTime: normTS,
                        open: open,
                        high: realHigh,
                        low: realLow,
                        close: close,
                        payoutPct: nil,
                        payoutSource: .syntheticFallback
                    )
                )
            } else if let obj = entry as? [String: Any],
                      let ts = Self.asDouble(obj["time"] ?? obj["openTime"]),
                      let open = Self.asDouble(obj["open"]),
                      let high = Self.asDouble(obj["high"]),
                      let low = Self.asDouble(obj["low"]),
                      let close = Self.asDouble(obj["close"])
            {
                let normTS = ts > 1e12 ? ts / 1000.0 : ts
                guard normTS + Double(timeframe.rawValue) <= nowEpoch + 1.0 else { continue }
                candles.append(
                    ClosedCandle(
                        symbol: symbol,
                        timeframe: timeframe,
                        openTime: normTS,
                        open: open,
                        high: max(open, close, high, low),
                        low: min(open, close, high, low),
                        close: close,
                        payoutPct: nil,
                        payoutSource: .syntheticFallback
                    )
                )
            }
        }

        guard !candles.isEmpty else { return [] }
        return [.historyChunk(symbol: symbol, timeframe: timeframe, index: index, bars: candles)]
    }

    private func parseOrderOpened(_ payload: Any?) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else {
            return [.parseAnomaly(eventName: "orders/opened", detail: "Expected dictionary payload")]
        }
        guard
            let orderID = Self.asStringID(dict["id"] ?? dict["orderId"] ?? dict["uid"]),
            let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String),
            let stake = Self.asDouble(dict["amount"] ?? dict["stake"]),
            let actionRaw = (dict["action"] as? String) ?? (dict["direction"] as? String)
        else {
            return [.parseAnomaly(eventName: "orders/opened", detail: "Missing required order fields")]
        }

        let dir: TradeDirection = actionRaw.lowercased().contains("put") || actionRaw.lowercased().contains("sell")
            ? .put : .call
        let openTime = Self.asDouble(dict["openTime"] ?? dict["openTimestamp"]) ?? Date().timeIntervalSince1970
        let closeTime = Self.asDouble(dict["closeTime"] ?? dict["closeTimestamp"]) ?? (openTime + 60)
        let isDemo = Self.asBool(dict["isDemo"]) ?? (Self.asInt(dict["accountType"]) == 1)

        return [
            .orderOpened(
                orderID: orderID,
                symbol: symbol,
                direction: dir,
                stake: stake,
                openTime: openTime > 1e12 ? openTime / 1000.0 : openTime,
                expiryTime: closeTime > 1e12 ? closeTime / 1000.0 : closeTime,
                isDemo: isDemo
            ),
        ]
    }

    private func parseOrderClosed(_ payload: Any?) -> [QXPassiveEvent] {
        var dicts: [[String: Any]] = []
        if let single = payload as? [String: Any] {
            if let deals = single["deals"] as? [[String: Any]] {
                dicts = deals
            } else {
                dicts = [single]
            }
        } else if let arr = payload as? [[String: Any]] {
            dicts = arr
        } else {
            return [.parseAnomaly(eventName: "orders/close", detail: "Unexpected orders/close payload type")]
        }

        var events: [QXPassiveEvent] = []
        for dict in dicts {
            guard
                let orderID = Self.asStringID(dict["id"] ?? dict["orderId"] ?? dict["uid"]),
                let profit = Self.asDouble(dict["profit"] ?? dict["netProfit"])
            else {
                events.append(.parseAnomaly(eventName: "orders/close", detail: "Missing id/profit in orders/close"))
                continue
            }
            let isDemo = Self.asBool(dict["isDemo"]) ?? (Self.asInt(dict["accountType"]) == 1)
            events.append(.orderClosed(orderID: orderID, profit: profit, isWin: profit > 0, isDemo: isDemo))
        }
        return events
    }

    // MARK: - Utilities

    private static func extractBinaryHeaderEventName(from header: String) -> String? {
        guard let bracketIdx = header.firstIndex(of: "[") else { return nil }
        let jsonStr = String(header[bracketIdx...])
        guard let data = jsonStr.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let name = arr.first as? String
        else {
            return nil
        }
        return name
    }

    private static func asDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func asInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func asBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            let iv = n.intValue
            if iv == 0 { return false }
            if iv == 1 { return true }
        }
        if let s = value as? String {
            let lower = s.lowercased()
            if lower == "true" || lower == "1" { return true }
            if lower == "false" || lower == "0" { return false }
        }
        return nil
    }

    private static func asStringID(_ value: Any?) -> String? {
        if let s = value as? String, !s.isEmpty { return s }
        if let i = value as? Int { return String(i) }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }
}
