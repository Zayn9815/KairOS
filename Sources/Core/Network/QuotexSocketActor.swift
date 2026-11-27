import Foundation

/// Single-socket mutually exclusive opt-in market-data/background relay actor.
///
/// Architectural Invariants:
/// - In **Focus Mode** (default), ALWAYS stays `.idle` (disconnected) and emits ZERO outbound frames.
/// - Background handoff is strictly gated behind `enableExperimentalBackgroundRelay` (default `false`)
///   and dials only 500 ms after `scenePhase == .background`, disconnecting immediately on `.active`.
/// - Market-data subscriptions (`instruments/update`, `history/load`) are strictly gated behind
///   `enableExperimentalMarketDataSubscriptions` (default `false`) and staggered by 100 ms.
/// - **Strictly Non-Trading**: Never emits order, stake, or purchase frames under any condition.
public actor QuotexSocketActor {
    public enum ConnectionState: String, Sendable, Equatable {
        case idle
        case connecting
        case connected
        case reconnecting
        case disabledByPolicy
    }

    public private(set) var state: ConnectionState = .idle
    public private(set) var outboundFramesSentCount: Int = 0
    public private(set) var lastError: String?

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var handoffDelayTask: Task<Void, Never>?
    private var sessionEvicted = false
    private let frameParser: QuotexFrameParser
    private var onEvents: (@Sendable ([QXPassiveEvent]) -> Void)?

    public init(frameParser: QuotexFrameParser) {
        self.frameParser = frameParser
    }

    public func setEventHandler(_ handler: @escaping @Sendable ([QXPassiveEvent]) -> Void) {
        self.onEvents = handler
    }

    public func currentState() -> ConnectionState {
        state
    }

    /// Focus Mode hard guarantee: disconnects any relay and remains `.idle`.
    public func enforceFocusModeIdle() {
        disconnect()
    }

    /// Opt-in background handoff 500 ms after app enters `.background`.
    public func scheduleBackgroundHandoff(
        ssid: String,
        host: String,
        enabledByUser: Bool
    ) {
        guard enabledByUser, !sessionEvicted, !ssid.isEmpty else {
            state = sessionEvicted ? .disabledByPolicy : .idle
            return
        }
        handoffDelayTask?.cancel()
        handoffDelayTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await self?.connect(host: host, ssid: ssid)
        }
    }

    /// Immediate disconnect when returning to foreground `.active` (prevents dual-SSID collision).
    public func disconnectForForegroundActive() {
        handoffDelayTask?.cancel()
        handoffDelayTask = nil
        disconnect()
    }

    public func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        if state != .disabledByPolicy {
            state = .idle
        }
    }

    /// Staggered (100 ms) market-data-only subscription for opted-in Watchlist pairs.
    /// Blocked in Focus Mode and blocked unless `enableExperimentalMarketDataSubscriptions == true`.
    public func subscribeMarketData(
        symbols: [String],
        scanMode: ScanMode,
        enabledByUser: Bool
    ) async {
        guard scanMode == .watchlist, enabledByUser, state == .connected else {
            return
        }
        for symbol in symbols.prefix(5) {
            let payload = "42[\"instruments/update\",{\"asset\":\"\(Self.escapeJSON(symbol))\",\"period\":60}]"
            await sendMarketDataFrameOnly(payload)
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Issues a market-data-only `history/load` frame when explicitly allowed.
    public func requestHistoryChunk(
        symbol: String,
        periodSeconds: Int,
        offsetSeconds: Int,
        indexCentiseconds: Int64,
        enabledByUser: Bool
    ) async {
        guard enabledByUser, state == .connected else { return }
        let frame = "42[\"history/load\",{\"asset\":\"\(Self.escapeJSON(symbol))\",\"index\":\(indexCentiseconds),\"time\":\(Int(Date().timeIntervalSince1970)),\"offset\":\(offsetSeconds),\"period\":\(periodSeconds)}]"
        await sendMarketDataFrameOnly(frame)
    }

    // MARK: - Internal Connection Loop

    private func connect(host: String, ssid: String) {
        guard state == .idle || state == .reconnecting else { return }
        let wsURLString = "wss://ws2.\(host)/socket.io/?EIO=3&transport=websocket"
        guard let url = URL(string: wsURLString) else { return }

        state = .connecting
        let task = URLSession.shared.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()
        state = .connected

        let authFrame = "42[\"authorization\",{\"session\":\"\(Self.escapeJSON(ssid))\",\"isDemo\":1}]"
        Task { [weak self] in
            await self?.sendMarketDataFrameOnly(authFrame)
        }

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let arrival = ServerClockSync.monotonicNowSeconds()
                let events: [QXPassiveEvent]
                switch message {
                case .string(let text):
                    events = await frameParser.parseTextFrame(text, monotonicArrivalSec: arrival)
                case .data(let data):
                    events = await frameParser.parseBinaryFrame(data, monotonicArrivalSec: arrival)
                @unknown default:
                    events = []
                }

                for event in events {
                    if case .authRejected = event {
                        sessionEvicted = true
                        state = .disabledByPolicy
                        disconnect()
                        return
                    }
                }
                if !events.isEmpty {
                    onEvents?(events)
                }
            } catch {
                if !Task.isCancelled {
                    lastError = error.localizedDescription
                    state = .reconnecting
                }
                return
            }
        }
    }

    /// Strict non-trading firewall: refuses any frame mentioning orders, stakes, or purchases.
    private func sendMarketDataFrameOnly(_ frame: String) async {
        let lower = frame.lowercased()
        let forbiddenTokens = ["orders/open", "order/open", "buy", "sell", "purchase", "stake", "amount"]
        for token in forbiddenTokens {
            if lower.contains(token) {
                return
            }
        }
        guard let task = webSocketTask else { return }
        do {
            try await task.send(.string(frame))
            outboundFramesSentCount += 1
        } catch {
            lastError = error.localizedDescription
        }
    }

    private static func escapeJSON(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
