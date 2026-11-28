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
    private var pendingBinaryEventsBySocket: [Int: [String]] = [:]
    private var config: ProtocolConfig
    private var lastPingSentBySocket: [Int: Double] = [:]

    public init(config: ProtocolConfig = .default) {
        self.config = config
    }

    public func updateConfig(_ newConfig: ProtocolConfig) {
        self.config = newConfig
    }

    public func resetQueue(for socketId: Int) {
        pendingBinaryEventsBySocket.removeValue(forKey: socketId)
        lastPingSentBySocket.removeValue(forKey: socketId)
    }

    public func resetAllQueues() {
        pendingBinaryEventsBySocket.removeAll(keepingCapacity: true)
        lastPingSentBySocket.removeAll(keepingCapacity: true)
    }

    public func resetQueue() {
        resetAllQueues()
    }

    public func notePingSent(at monotonicSec: Double, socketId: Int = 0) {
        lastPingSentBySocket[socketId] = monotonicSec
    }

    /// Pops one pending binary header when an oversized (> 512 KB) binary frame is truncated in JS
    /// so subsequent `45N-` frames on the same socket never desynchronize.
    public func consumeTruncatedBinaryFrame(socketId: Int = 0) -> [QXPassiveEvent] {
        guard var queue = pendingBinaryEventsBySocket[socketId], !queue.isEmpty else {
            return []
        }
        let dropped = queue.removeFirst()
        pendingBinaryEventsBySocket[socketId] = queue
        return [.parseAnomaly(eventName: dropped, detail: "Binary payload exceeded 512 KB limit and was skipped")]
    }

    // MARK: - Text Frame Ingestion

    public func parseTextFrame(
        _ text: String,
        monotonicArrivalSec: Double,
        socketId: Int = 0,
        serverNowEpochSec: Double? = nil
    ) -> [QXPassiveEvent] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Engine.IO pong ("3")
        if trimmed == "3" {
            if let sent = lastPingSentBySocket.removeValue(forKey: socketId) {
                let rtt = max(0.0, monotonicArrivalSec - sent)
                return [.engineIOPong(rttSeconds: rtt)]
            }
            return []
        }

        // Socket.IO binary header: 45N-["eventName",{"_placeholder":true,"num":0},...]
        if let header = Self.extractBinaryHeader(from: trimmed) {
            var queue = pendingBinaryEventsBySocket[socketId] ?? []
            for _ in 0..<header.attachmentCount {
                queue.append(header.eventName)
            }
            if queue.count > 128 {
                queue.removeFirst(queue.count - 128)
            }
            pendingBinaryEventsBySocket[socketId] = queue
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
            return dispatchEvent(
                name: eventName,
                payload: payload,
                monotonicArrivalSec: monotonicArrivalSec,
                serverNowEpochSec: serverNowEpochSec
            )
        }

        return []
    }

    // MARK: - Binary Frame Ingestion (FIFO 45N- Binding)

    public func parseBinaryFrame(
        _ rawData: Data,
        monotonicArrivalSec: Double,
        socketId: Int = 0,
        serverNowEpochSec: Double? = nil
    ) -> [QXPassiveEvent] {
        guard var queue = pendingBinaryEventsBySocket[socketId], !queue.isEmpty else {
            return []
        }
        let eventName = queue.removeFirst()
        pendingBinaryEventsBySocket[socketId] = queue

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

        return dispatchEvent(
            name: eventName,
            payload: parsed,
            monotonicArrivalSec: monotonicArrivalSec,
            serverNowEpochSec: serverNowEpochSec
        )
    }

    public func parseBinaryBase64(
        _ base64: String,
        monotonicArrivalSec: Double,
        socketId: Int = 0,
        serverNowEpochSec: Double? = nil
    ) -> [QXPassiveEvent] {
        guard let data = Data(base64Encoded: base64) else {
            _ = consumeTruncatedBinaryFrame(socketId: socketId)
            return [.parseAnomaly(eventName: "binary_base64", detail: "Invalid base64 binary frame")]
        }
        return parseBinaryFrame(
            data,
            monotonicArrivalSec: monotonicArrivalSec,
            socketId: socketId,
            serverNowEpochSec: serverNowEpochSec
        )
    }

    /// Parses a binary attachment already zero-copy decoded to a UTF-8 JSON string in JS.
    public func parseBinaryJSONText(
        _ jsonText: String,
        monotonicArrivalSec: Double,
        socketId: Int = 0,
        serverNowEpochSec: Double? = nil
    ) -> [QXPassiveEvent] {
        guard var queue = pendingBinaryEventsBySocket[socketId], !queue.isEmpty else {
            return []
        }
        let eventName = queue.removeFirst()
        pendingBinaryEventsBySocket[socketId] = queue

        guard let data = jsonText.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data)
        else {
            return [.parseAnomaly(eventName: eventName, detail: "Decoded UTF-8 binary payload is not valid JSON (\(jsonText.utf8.count) bytes)")]
        }

        return dispatchEvent(
            name: eventName,
            payload: parsed,
            monotonicArrivalSec: monotonicArrivalSec,
            serverNowEpochSec: serverNowEpochSec
        )
    }

    // MARK: - Event Dispatch

    private func dispatchEvent(
        name: String,
        payload: Any?,
        monotonicArrivalSec: Double,
        serverNowEpochSec: Double? = nil
    ) -> [QXPassiveEvent] {
        let lower = name.lowercased()

        switch lower {
        case "quotes/stream", "quotes/update", "tick":
            return parseQuotesStream(payload, monotonicArrivalSec: monotonicArrivalSec)

        case "depth/change", "depth", "sentiment/update", "traders/mood":
            return parseDepthSentiment(payload)

        case "instruments/list":
            return parseInstrumentsList(payload, eventName: name)

        case "instruments/update":
            return parseInstrumentsUpdate(payload)

        case "settings/apply", "settings/list":
            return parseSettingsApply(payload)

        case "s_authorization", "authorization", "authorization/reject":
            return parseAuthorization(name: lower, payload: payload)

        case "balance", "balance/update", "profile/balance":
            return parseBalance(payload)

        case "history/load", "history/list", "history/list/v2":
            return parseHistoryChunk(payload, serverNowEpochSec: serverNowEpochSec)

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
            let ratio = max(0.0, min(1.0, rawValue / 100.0))
            events.append(.depthSentimentUpdated(symbol: symbol, callRatio: ratio))
        }

        // Format verified from live iPhone capture: [["ATOUSD_otc", 3]] (0...100 scale)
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
            if let info = parseInstrumentRow(row, now: now) {
                instruments.append(info)
            } else {
                structuralErrors += 1
            }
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

    /// Dedicated branch for single-asset or incremental `"instruments/update"` frames.
    /// NEVER emits an `"instruments/list"` schema anomaly or `.signalsDisabled`.
    private func parseInstrumentsUpdate(_ payload: Any?) -> [QXPassiveEvent] {
        let now = Date().timeIntervalSince1970
        var instruments: [InstrumentInfo] = []

        if let rows = payload as? [[Any]] {
            for row in rows {
                if let info = parseInstrumentRow(row, now: now) {
                    instruments.append(info)
                }
            }
        } else if let row = payload as? [Any] {
            if let nested = row.first as? [[Any]] {
                for r in nested {
                    if let info = parseInstrumentRow(r, now: now) {
                        instruments.append(info)
                    }
                }
            } else if let info = parseInstrumentRow(row, now: now) {
                instruments.append(info)
            }
        } else if let dict = payload as? [String: Any] {
            if let nestedRows = dict["data"] as? [[Any]] {
                for row in nestedRows {
                    if let info = parseInstrumentRow(row, now: now) {
                        instruments.append(info)
                    }
                }
            } else if let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String), !symbol.isEmpty {
                let displayName = (dict["name"] as? String) ?? (dict["displayName"] as? String) ?? symbol
                let isOpen = Self.asBool(dict["isOpen"] ?? dict["open"]) ?? true
                let std = Self.asDouble(dict["payment"] ?? dict["standardPayout"] ?? dict["profit"]) ?? -1.0
                let turbo = Self.asDouble(dict["turbo_payment"] ?? dict["turboPayout"]) ?? std
                let payoutValid = (!isOpen && (std == 0 || turbo == 0))
                    || ((1.0...100.0).contains(std) && (1.0...100.0).contains(turbo))
                if payoutValid {
                    let isOTC = symbol.lowercased().contains("_otc") || displayName.lowercased().contains("otc")
                    instruments.append(
                        InstrumentInfo(
                            numericID: Self.asInt(dict["id"]) ?? 0,
                            symbol: symbol,
                            displayName: displayName,
                            marketKind: isOTC ? .otc : .live,
                            isOpen: isOpen,
                            standardPayoutPct: std,
                            turboPayoutPct: turbo,
                            updatedAt: now
                        )
                    )
                }
            }
        }

        return instruments.isEmpty ? [] : [.instrumentsList(instruments)]
    }

    private func parseInstrumentRow(_ row: [Any], now: TimeInterval) -> InstrumentInfo? {
        let maxNeeded = max(
            config.colSymbol,
            config.colDisplayName,
            config.colStandardPayout,
            config.colIsOpen,
            config.colTurboPayout
        )
        guard maxNeeded >= 0,
              config.colSymbol >= 0,
              config.colDisplayName >= 0,
              config.colStandardPayout >= 0,
              config.colIsOpen >= 0,
              config.colTurboPayout >= 0,
              row.count > maxNeeded
        else {
            return nil
        }

        let numericID = Self.asInt(row[0]) ?? 0
        guard let symbol = row[config.colSymbol] as? String, !symbol.isEmpty else {
            return nil
        }
        let displayName = (row[config.colDisplayName] as? String) ?? symbol
        guard let isOpen = Self.asBool(row[config.colIsOpen]) else {
            return nil
        }
        let standardPayout = Self.asDouble(row[config.colStandardPayout]) ?? -1.0
        let turboPayout = Self.asDouble(row[config.colTurboPayout]) ?? standardPayout

        let payoutValid = (!isOpen && (standardPayout == 0 || turboPayout == 0))
            || ((1.0...100.0).contains(standardPayout) && (1.0...100.0).contains(turboPayout))
        guard payoutValid else {
            return nil
        }

        let isOTC = symbol.lowercased().contains("_otc")
            || displayName.lowercased().contains("otc")
        return InstrumentInfo(
            numericID: numericID,
            symbol: symbol,
            displayName: displayName,
            marketKind: isOTC ? .otc : .live,
            isOpen: isOpen,
            standardPayoutPct: standardPayout,
            turboPayoutPct: turboPayout,
            updatedAt: now
        )
    }

    private func parseSettingsApply(_ payload: Any?) -> [QXPassiveEvent] {
        guard let topDict = payload as? [String: Any] else { return [] }
        let nestedDict = (topDict["settings"] as? [String: Any])
            ?? (topDict["data"] as? [String: Any])
            ?? topDict

        var events: [QXPassiveEvent] = []

        let symbol = (nestedDict["asset"] as? String)
            ?? (nestedDict["symbol"] as? String)
            ?? (nestedDict["activeAsset"] as? String)
            ?? (topDict["asset"] as? String)
            ?? (topDict["symbol"] as? String)
            ?? (topDict["activeAsset"] as? String)
        if let symbol, !symbol.isEmpty {
            events.append(.activeChartSymbolChanged(symbol: symbol))
        }

        let expiryTS = Self.asDouble(
            nestedDict["time"] ?? nestedDict["expiration"] ?? nestedDict["closeTime"]
                ?? topDict["time"] ?? topDict["expiration"] ?? topDict["closeTime"]
        ) ?? 0
        let duration = Self.asInt(
            nestedDict["duration"] ?? nestedDict["period"] ?? nestedDict["timer"]
                ?? topDict["duration"] ?? topDict["period"] ?? topDict["timer"]
        )
        let modeRaw = (
            nestedDict["mode"] as? String
                ?? nestedDict["expiryMode"] as? String
                ?? topDict["mode"] as? String
                ?? topDict["expiryMode"] as? String
                ?? "time"
        ).lowercased()
        let expiryMode: ExpiryMode = modeRaw.contains("timer") ? .timer : .time

        if expiryTS > 0 || duration != nil {
            let normalizedTS = expiryTS > 1e12 ? expiryTS / 1000.0 : expiryTS
            events.append(
                .uiSettingsApplied(
                    symbol: symbol ?? "",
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
        let rawDemo = dict["isDemo"] ?? dict["demo"] ?? dict["is_demo"]
        guard let isDemo = Self.asBool(rawDemo) else {
            return []
        }
        let ssid = (dict["session"] as? String) ?? (dict["ssid"] as? String) ?? ""
        return [.authenticated(ssid: ssid, isDemo: isDemo)]
    }

    private func parseBalance(_ payload: Any?) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        let live = Self.asDouble(dict["liveBalance"] ?? dict["realBalance"] ?? dict["live"]) ?? 0
        let demo = Self.asDouble(dict["demoBalance"] ?? dict["demo"]) ?? 0
        let isDemo = Self.asBool(dict["isDemo"]) ?? (dict["accountType"] as? String == "demo")
        return [.balanceUpdated(liveBalance: live, demoBalance: demo, isDemoActive: isDemo)]
    }

    private func parseHistoryChunk(_ payload: Any?, serverNowEpochSec: Double? = nil) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        guard let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String), !symbol.isEmpty else {
            return []
        }
        let periodSec = Self.asInt(dict["period"] ?? dict["timeframe"]) ?? -1
        guard let timeframe = Timeframe(rawValue: periodSec) else {
            return []
        }
        let index = Self.asInt64(dict["index"]) ?? 0

        // Prioritize non-empty arrays: (1) dict["data"], (2) dict["candles"], (3) dict["history"]
        // so an empty candles: [] never shadows a populated dict["data"].
        let candidateKeys = ["data", "candles", "history"]
        var rawBars: [Any] = []
        for key in candidateKeys {
            if let arr = dict[key] as? [Any], !arr.isEmpty {
                rawBars = arr
                break
            }
        }
        guard !rawBars.isEmpty else { return [] }

        let nowEpoch = serverNowEpochSec ?? Date().timeIntervalSince1970

        // Pass 1: Extract 5/6-element candle rows and 2-element [timestamp, price] tick tuples
        var arrayRows: [(ts: Double, v1: Double, v2: Double, v3: Double, v4: Double, tickCount: Int?)] = []
        arrayRows.reserveCapacity(rawBars.count)
        var tickTuples: [(ts: Double, price: Double)] = []

        var scoreOHLC = 0
        var scoreOCHL = 0
        let eps = 1e-12

        for entry in rawBars {
            guard let arr = entry as? [Any] else { continue }
            if arr.count >= 5,
               let ts = Self.asDouble(arr[0]),
               let v1 = Self.asDouble(arr[1]),
               let v2 = Self.asDouble(arr[2]),
               let v3 = Self.asDouble(arr[3]),
               let v4 = Self.asDouble(arr[4]),
               ts.isFinite, ts > 0, v1.isFinite, v2.isFinite, v3.isFinite, v4.isFinite,
               v1 > 0, v2 > 0, v3 > 0, v4 > 0
            {
                let ticks: Int? = arr.count >= 6 ? Self.asInt(arr[5]).flatMap { $0 > 0 ? $0 : nil } : nil
                arrayRows.append((ts, v1, v2, v3, v4, ticks))
                let minV = min(v1, v2, v3, v4)
                let maxV = max(v1, v2, v3, v4)
                guard maxV - minV > eps else { continue }

                // Hypothesis A: [t, o, h, l, c] -> o=v1, h=v2, l=v3, c=v4
                if abs(v1 - v4) > eps {
                    if v2 >= max(v1, v4) - eps && v3 <= min(v1, v4) + eps && v2 >= v3 - eps {
                        scoreOHLC += 1
                    }
                }
                // Hypothesis B: [t, o, c, h, l] -> o=v1, c=v2, h=v3, l=v4
                if abs(v1 - v2) > eps {
                    if v3 >= max(v1, v2) - eps && v4 <= min(v1, v2) + eps && v3 >= v4 - eps {
                        scoreOCHL += 1
                    }
                }
            } else if arr.count == 2,
                      let rawTS = Self.asDouble(arr[0]),
                      let price = Self.asDouble(arr[1]),
                      rawTS.isFinite, rawTS > 0, price.isFinite, price > 0
            {
                let normTS = rawTS > 1e12 ? rawTS / 1000.0 : rawTS
                tickTuples.append((normTS, price))
            }
        }

        let useOHLCLayout = scoreOHLC > scoreOCHL
        var candles: [ClosedCandle] = []
        candles.reserveCapacity(rawBars.count)

        for row in arrayRows {
            let normTS = row.ts > 1e12 ? row.ts / 1000.0 : row.ts
            guard normTS.isFinite, normTS + Double(timeframe.rawValue) <= nowEpoch + 1.0 else { continue }

            let open = row.v1
            let close: Double
            let rawHigh: Double
            let rawLow: Double
            if useOHLCLayout {
                rawHigh = row.v2
                rawLow = row.v3
                close = row.v4
            } else {
                close = row.v2
                rawHigh = row.v3
                rawLow = row.v4
            }
            let realHigh = max(open, close, rawHigh, rawLow)
            let realLow = min(open, close, rawHigh, rawLow)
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
                    payoutSource: .syntheticFallback,
                    tickCount: row.tickCount
                )
            )
        }

        // Bucket 2-element [timestamp, price] tick tuples into UTC-floored closed OHLC bars
        if !tickTuples.isEmpty {
            tickTuples.sort { $0.ts < $1.ts }
            let periodD = Double(timeframe.rawValue)
            var currentOpenTime: Double?
            var openP = 0.0
            var highP = 0.0
            var lowP = 0.0
            var closeP = 0.0
            var tickCnt = 0

            func flushBucketIfClosed() {
                guard let ot = currentOpenTime, tickCnt > 0 else { return }
                // Drop trailing forming bucket
                guard ot + periodD <= nowEpoch else { return }
                candles.append(
                    ClosedCandle(
                        symbol: symbol,
                        timeframe: timeframe,
                        openTime: ot,
                        open: openP,
                        high: max(openP, closeP, highP, lowP),
                        low: min(openP, closeP, highP, lowP),
                        close: closeP,
                        payoutPct: nil,
                        payoutSource: .syntheticFallback,
                        tickCount: tickCnt
                    )
                )
            }

            for item in tickTuples {
                let bucketOpen = floor(item.ts / periodD) * periodD
                if let cur = currentOpenTime, abs(bucketOpen - cur) < 0.5 {
                    highP = max(highP, item.price)
                    lowP = min(lowP, item.price)
                    closeP = item.price
                    tickCnt += 1
                } else {
                    flushBucketIfClosed()
                    currentOpenTime = bucketOpen
                    openP = item.price
                    highP = item.price
                    lowP = item.price
                    closeP = item.price
                    tickCnt = 1
                }
            }
            flushBucketIfClosed()
        }

        // Dictionary-format candle rows
        for entry in rawBars {
            if let obj = entry as? [String: Any],
               let ts = Self.asDouble(obj["time"] ?? obj["openTime"]),
               let open = Self.asDouble(obj["open"]),
               let high = Self.asDouble(obj["high"]),
               let low = Self.asDouble(obj["low"]),
               let close = Self.asDouble(obj["close"]),
               ts.isFinite, ts > 0, open.isFinite, high.isFinite, low.isFinite, close.isFinite,
               open > 0, high > 0, low > 0, close > 0
            {
                let normTS = ts > 1e12 ? ts / 1000.0 : ts
                guard normTS + Double(timeframe.rawValue) <= nowEpoch + 1.0 else { continue }
                let ticks = Self.asInt(obj["ticks"] ?? obj["tickCount"]).flatMap { $0 > 0 ? $0 : nil }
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
                        payoutSource: .syntheticFallback,
                        tickCount: ticks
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
            let actionRaw = (dict["action"] as? String) ?? (dict["direction"] as? String),
            stake.isFinite, stake > 0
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
                let profit = Self.asDouble(dict["profit"] ?? dict["netProfit"]),
                profit.isFinite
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

    private static func extractBinaryHeader(from header: String) -> (attachmentCount: Int, eventName: String)? {
        guard header.hasPrefix("45") else { return nil }
        let after45 = header.dropFirst(2)
        guard let dashIdx = after45.firstIndex(of: "-") else { return nil }
        let digits = after45[..<dashIdx]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber),
              let count = Int(digits), count >= 1
        else {
            return nil
        }

        let remainder = after45[after45.index(after: dashIdx)...]
        guard let bracketIdx = remainder.firstIndex(of: "[") else { return nil }
        let jsonStr = String(remainder[bracketIdx...])
        guard let data = jsonStr.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let name = arr.first as? String,
              !name.isEmpty
        else {
            return nil
        }
        return (attachmentCount: min(count, 16), eventName: name)
    }

    private static func asDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let i = value as? Int { return Double(i) }
        if let i64 = value as? Int64 { return Double(i64) }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }

    private static func asInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double {
            guard d.isFinite, d >= Double(Int.min), d < Double(Int.max) else { return nil }
            return Int(d)
        }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            guard d.isFinite, d >= Double(Int.min), d < Double(Int.max) else { return nil }
            return Int(d)
        }
        if let s = value as? String {
            if let i = Int(s) { return i }
            if let d = Double(s), d.isFinite, d >= Double(Int.min), d < Double(Int.max) { return Int(d) }
        }
        return nil
    }

    private static func asInt64(_ value: Any?) -> Int64? {
        if let i = value as? Int64 { return i }
        if let i = value as? Int { return Int64(i) }
        if let d = value as? Double {
            guard d.isFinite, d >= Double(Int64.min), d < Double(Int64.max) else { return nil }
            return Int64(d)
        }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            guard d.isFinite, d >= Double(Int64.min), d < Double(Int64.max) else { return nil }
            return Int64(d)
        }
        if let s = value as? String {
            if let i = Int64(s) { return i }
            if let d = Double(s), d.isFinite, d >= Double(Int64.min), d < Double(Int64.max) { return Int64(d) }
        }
        return nil
    }

    private static func asBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let i = value as? Int {
            if i == 0 { return false }
            if i == 1 { return true }
            return nil
        }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            let d = n.doubleValue
            guard d.isFinite else { return nil }
            if d == 0.0 { return false }
            if d == 1.0 { return true }
            return nil
        }
        if let s = value as? String {
            let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
