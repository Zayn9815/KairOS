import Foundation
import Observation
import os
import Security
import WebKit

private struct RawTickBatchItem: Sendable {
    let symbol: String
    let serverTimestamp: TimeInterval
    let price: Double
    let captureMonoSec: Double
}

private struct RawSnifferEnvelope: Sendable {
    let kind: CapturedFrameKind
    let eventTag: String
    let socketId: Int
    let url: String
    let byteLength: Int
    let truncated: Bool
    let monotonicArrivalSec: Double
    let textPayload: String?
    let utf8BinaryPayload: String?
    let base64Payload: String?
    let lifecycleState: String?
    let lifecycleCode: Int
    let tickBatchFlushMonoSec: Double?
    let tickBatchItems: [RawTickBatchItem]
    let domSnapshot: DOMStateSnapshot?
    let domSentimentAsset: String?
    let domSentimentCallRatio: Double?
    let scrollbackStatus: String?
    let scrollbackDetail: String?
    let payloadPreview: String
}

private struct PipelineHandles: Sendable {
    var continuation: AsyncStream<RawSnifferEnvelope>.Continuation?
    var consumerTask: Task<Void, Never>?
}

/// `@MainActor` owner of the single persistent Quotex `WKWebView`.
///
/// Crash-Proof LiveContainer / iOS 26 Lifecycle:
/// - Does NOT instantiate `WKWebView` during `KairosApp.init()` (before `UIWindowScene` exists).
/// - Creates `WKWebView` lazily inside `makeOrReuseWebView()` called strictly from
///   `UIViewRepresentable.makeUIView(context:) -> WKWebView`, returning `WKWebView` directly
///   with zero wrapper `UIView` reparenting.
/// - Implements both `WKNavigationDelegate` and `WKUIDelegate` (blocking popup hijacks).
/// - Registers `qxTelemetry` strictly in `WKContentWorld.defaultClient` (never `.page`) and
///   bridges `.page <-> .defaultClient` over per-session cryptographic random CustomEvent nonces.
/// - Serializes all `qxTelemetry` frames through an `AsyncStream` behind `OSAllocatedUnfairLock`
///   consumed on a single detached worker to preserve `45N-` FIFO ordering under Swift 6.0.
@MainActor
@Observable
public final class QuotexBridgeController: NSObject, WKNavigationDelegate, WKUIDelegate {
    public private(set) var webView: WKWebView?
    public private(set) var isConnected: Bool = false
    public private(set) var isLoading: Bool = false
    public private(set) var currentURL: URL
    public private(set) var lastSnifferEventTag: String = "Idle"
    public private(set) var totalFramesCaptured: Int = 0
    public private(set) var jetsamReloadCount: Int = 0
    public private(set) var isActivePaginationRunning: Bool = false

    private let protocolConfigStore: ProtocolConfigStore
    private let frameParser: QuotexFrameParser
    private var onPassiveEvents: (@MainActor ([QXPassiveEvent]) -> Void)?
    private var lastLoadedURL: URL
    @ObservationIgnored private var activeSocketIds: Set<Int> = []
    @ObservationIgnored private var rawFramesCapturedCount: Int = 0
    @ObservationIgnored private var lastFrameCountPublishMono: Double = 0.0
    @ObservationIgnored private let pipelineLock = OSAllocatedUnfairLock<PipelineHandles>(initialState: PipelineHandles())
    @ObservationIgnored private var telemetryEventName: String = ""
    @ObservationIgnored private var commandEventName: String = ""
    @ObservationIgnored private var activePaginationTask: Task<Int, Never>?
    @ObservationIgnored private var paginationGeneration: UInt64 = 0
    @ObservationIgnored private var paginationAsset: String = ""
    @ObservationIgnored private var paginationPeriod: Int = 0
    @ObservationIgnored private var paginationChunksObserved: Int = 0
    @ObservationIgnored private var paginationBarsObserved: Int = 0
    @ObservationIgnored private var paginationOldestObservedTS: TimeInterval?

    public init(
        initialURL: URL,
        protocolConfigStore: ProtocolConfigStore,
        frameParser: QuotexFrameParser
    ) {
        self.currentURL = initialURL
        self.lastLoadedURL = initialURL
        self.protocolConfigStore = protocolConfigStore
        self.frameParser = frameParser
        super.init()
        startSerialConsumerPipeline()
    }

    deinit {
        let handles = pipelineLock.withLock { state -> PipelineHandles in
            let copy = state
            state.continuation = nil
            state.consumerTask = nil
            return copy
        }
        handles.continuation?.finish()
        handles.consumerTask?.cancel()
    }

    private func startSerialConsumerPipeline() {
        let (stream, continuation) = AsyncStream<RawSnifferEnvelope>.makeStream(
            bufferingPolicy: .bufferingOldest(4096)
        )

        let configStore = protocolConfigStore
        let parser = frameParser

        let worker = Task.detached(priority: .userInitiated) { [weak self] in
            for await env in stream {
                if Task.isCancelled { break }

                let frame = CapturedRawFrame(
                    kind: env.kind,
                    eventTag: env.eventTag,
                    socketId: env.socketId,
                    url: env.url,
                    payloadPreview: env.payloadPreview,
                    byteLength: env.byteLength,
                    truncated: env.truncated,
                    monotonicSec: env.monotonicArrivalSec
                )
                await configStore.appendCapturedFrame(frame)

                var parsedEvents: [QXPassiveEvent] = []
                switch env.kind {
                case .inboundText:
                    if let text = env.textPayload {
                        parsedEvents = await parser.parseTextFrame(
                            text,
                            monotonicArrivalSec: env.monotonicArrivalSec,
                            socketId: env.socketId
                        )
                    }

                case .inboundBinary:
                    if let utf8 = env.utf8BinaryPayload, !utf8.isEmpty {
                        parsedEvents = await parser.parseBinaryJSONText(
                            utf8,
                            monotonicArrivalSec: env.monotonicArrivalSec,
                            socketId: env.socketId
                        )
                    } else if env.truncated {
                        parsedEvents = await parser.consumeTruncatedBinaryFrame(socketId: env.socketId)
                    } else if let base64 = env.base64Payload, !base64.isEmpty {
                        parsedEvents = await parser.parseBinaryBase64(
                            base64,
                            monotonicArrivalSec: env.monotonicArrivalSec,
                            socketId: env.socketId
                        )
                    }

                case .pingSent:
                    await parser.notePingSent(at: env.monotonicArrivalSec, socketId: env.socketId)

                case .tickBatch:
                    let flushMono = env.tickBatchFlushMonoSec ?? 0.0
                    parsedEvents.reserveCapacity(env.tickBatchItems.count)
                    for item in env.tickBatchItems {
                        let ageSec = flushMono > 0 ? max(0.0, flushMono - item.captureMonoSec) : 0.0
                        let reconstructedMono = env.monotonicArrivalSec - ageSec
                        parsedEvents.append(
                            .tick(
                                TickEvent(
                                    symbol: item.symbol,
                                    serverTimestamp: item.serverTimestamp,
                                    monotonicArrivalSec: reconstructedMono,
                                    price: item.price,
                                    source: .sniffer
                                )
                            )
                        )
                    }

                case .lifecycle:
                    if env.lifecycleState == "close" || env.lifecycleState == "error" {
                        await parser.resetQueue(for: env.socketId)
                    }

                case .domState:
                    if let snap = env.domSnapshot {
                        parsedEvents.append(.domState(snap))
                        if let sym = snap.symbol, !sym.isEmpty, let ratio = snap.crowdCallRatio {
                            parsedEvents.append(.depthSentimentUpdated(symbol: sym, callRatio: ratio))
                        }
                    }

                case .domSentimentProbe:
                    if let sym = env.domSentimentAsset, !sym.isEmpty, let ratio = env.domSentimentCallRatio {
                        parsedEvents.append(.depthSentimentUpdated(symbol: sym, callRatio: ratio))
                    }

                case .scrollbackStatus:
                    if let status = env.scrollbackStatus {
                        parsedEvents.append(.scrollbackStatus(status: status, detail: env.scrollbackDetail))
                    }

                case .snifferReady, .unknown:
                    break
                }

                if !parsedEvents.isEmpty {
                    let eventsToDeliver = parsedEvents
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        for ev in eventsToDeliver {
                            if case .historyChunk(let sym, let tf, _, let bars) = ev {
                                self.recordPaginationChunk(symbol: sym, periodSec: tf.rawValue, bars: bars)
                            }
                        }
                        self.onPassiveEvents?(eventsToDeliver)
                    }
                }
            }
        }

        pipelineLock.withLock { state in
            state.continuation = continuation
            state.consumerTask = worker
        }
    }

    private static func generateRandomHexNonce(byteCount: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for i in 0..<byteCount {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Lazily constructs the single persistent `WKWebView` strictly inside `makeUIView`
    /// once UIKit's `UIWindowScene` is active.
    public func makeOrReuseWebView() -> WKWebView {
        if let existing = webView {
            return existing
        }

        let tNonce = "qx_t_\(Self.generateRandomHexNonce(byteCount: 16))"
        let cNonce = "qx_c_\(Self.generateRandomHexNonce(byteCount: 16))"
        self.telemetryEventName = tNonce
        self.commandEventName = cNonce

        let userContentController = WKUserContentController()
        let weakProxy = WeakScriptMessageProxy(target: self)
        // Register qxTelemetry strictly in WKContentWorld.defaultClient (NEVER .page)
        userContentController.add(weakProxy, contentWorld: .defaultClient, name: "qxTelemetry")

        // Compact .defaultClient relay script listening on the cryptographic telemetry nonce
        let relaySource = """
        (function () {
          "use strict";
          const TELEMETRY_EVENT = "\(tNonce)";
          document.addEventListener(TELEMETRY_EVENT, function (event) {
            try {
              if (!event || typeof event.detail !== "string") return;
              const parsed = JSON.parse(event.detail);
              if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return;
              const webkit = window.webkit;
              if (webkit && webkit.messageHandlers && webkit.messageHandlers.qxTelemetry) {
                webkit.messageHandlers.qxTelemetry.postMessage(parsed);
              }
            } catch (_) {}
          });
        })();
        """
        let relayScript = WKUserScript(
            source: relaySource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .defaultClient
        )
        userContentController.addUserScript(relayScript)

        if let scriptURL = Bundle.main.url(forResource: "WebSocketSniffer", withExtension: "js"),
           let rawSource = try? String(contentsOf: scriptURL, encoding: .utf8)
        {
            let substituted = rawSource
                .replacingOccurrences(of: "__KAIROS_TELEMETRY_EVENT__", with: tNonce)
                .replacingOccurrences(of: "__KAIROS_CMD_EVENT__", with: cNonce)
            let snifferScript = WKUserScript(
                source: substituted,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
            userContentController.addUserScript(snifferScript)
        } else {
            CrashAndErrorLogger.shared.log(.error, category: "WebView", "WebSocketSniffer.js missing from bundle")
        }

        if let helperURL = Bundle.main.url(forResource: "AssetSwitchHelper", withExtension: "js"),
           let helperSource = try? String(contentsOf: helperURL, encoding: .utf8)
        {
            let helperScript = WKUserScript(
                source: helperSource,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: .defaultClient
            )
            userContentController.addUserScript(helperScript)
        } else {
            CrashAndErrorLogger.shared.log(.warning, category: "WebView", "AssetSwitchHelper.js missing from bundle")
        }

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = userContentController
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let wv = WKWebView(frame: .zero, configuration: configuration)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isOpaque = false
        wv.backgroundColor = UIColor(red: 5.0 / 255.0, green: 15.0 / 255.0, blue: 32.0 / 255.0, alpha: 1.0)
        wv.scrollView.backgroundColor = wv.backgroundColor
        wv.allowsBackForwardNavigationGestures = false

        self.webView = wv
        wv.load(URLRequest(url: lastLoadedURL))
        CrashAndErrorLogger.shared.log(.info, category: "WebView", "WKWebView mounted cleanly on UIWindowScene: \(lastLoadedURL.absoluteString)")
        return wv
    }

    public func setPassiveEventHandler(_ handler: @escaping @MainActor ([QXPassiveEvent]) -> Void) {
        self.onPassiveEvents = handler
    }

    public func load(url: URL) {
        self.currentURL = url
        self.lastLoadedURL = url
        self.webView?.load(URLRequest(url: url))
    }

    public func reload() {
        self.webView?.load(URLRequest(url: lastLoadedURL))
    }

    // MARK: - Stealth Read-Only Active history/load Pagination

    public func cancelActiveHistoryPagination() {
        paginationGeneration &+= 1
        activePaginationTask?.cancel()
        activePaginationTask = nil
        isActivePaginationRunning = false
    }

    private func recordPaginationChunk(symbol: String, periodSec: Int, bars: [ClosedCandle]) {
        guard isActivePaginationRunning else { return }
        guard symbol.caseInsensitiveCompare(paginationAsset) == .orderedSame,
              periodSec == paginationPeriod
        else { return }
        paginationChunksObserved += 1
        paginationBarsObserved += bars.count
        if let minTS = bars.map(\.openTime).min() {
            if let existing = paginationOldestObservedTS {
                paginationOldestObservedTS = min(existing, minTS)
            } else {
                paginationOldestObservedTS = minTS
            }
        }
    }

    /// Dispatches paced, strictly read-only `history/load` requests via the cryptographic
    /// `.defaultClient -> .page` CustomEvent bridge. Enforces a single in-flight pagination
    /// per pair (cancelling any prior pair on switch).
    @discardableResult
    public func requestActiveHistoryPagination(
        asset: String,
        period: Int,
        targetBars: Int = 200,
        initialAnchorTime: TimeInterval? = nil
    ) async -> Int {
        cancelActiveHistoryPagination()

        guard let webView, !asset.isEmpty, period > 0, !commandEventName.isEmpty else {
            return 0
        }

        paginationGeneration &+= 1
        let myGen = paginationGeneration
        paginationAsset = asset
        paginationPeriod = period
        paginationChunksObserved = 0
        paginationBarsObserved = 0
        paginationOldestObservedTS = initialAnchorTime
        isActivePaginationRunning = true

        let cmdEvent = commandEventName
        let desiredBars = max(15, targetBars)
        let task = Task { @MainActor [weak self, weak webView] () -> Int in
            guard let self, let webView else { return 0 }
            defer {
                if self.paginationGeneration == myGen {
                    self.isActivePaginationRunning = false
                    self.activePaginationTask = nil
                }
            }

            let stepSec: Int64 = 2940
            let offsetSec = 3600
            let estimatedSpan = Double(desiredBars) * Double(period)
            let maxPages = max(2, min(12, Int(ceil(estimatedSpan / Double(stepSec))) + 2))

            var anchorTime = Int64((initialAnchorTime ?? Date().timeIntervalSince1970).rounded())
            var consecutiveEmptyPages = 0

            for page in 0..<maxPages {
                if Task.isCancelled || self.paginationGeneration != myGen { break }
                if self.paginationBarsObserved >= desiredBars { break }

                let chunksBefore = self.paginationChunksObserved
                let oldestBefore = self.paginationOldestObservedTS
                let indexVal = Int64(Date().timeIntervalSince1970 * 100.0)

                let cmdDict: [String: Any] = [
                    "event": "history/load",
                    "payload": [
                        "asset": asset,
                        "index": indexVal,
                        "time": anchorTime,
                        "offset": offsetSec,
                        "period": period,
                    ],
                ]

                guard let jsonData = try? JSONSerialization.data(withJSONObject: cmdDict),
                      let jsonString = String(data: jsonData, encoding: .utf8),
                      let escapedDetailData = try? JSONSerialization.data(withJSONObject: [jsonString]),
                      let escapedDetailArr = String(data: escapedDetailData, encoding: .utf8)
                else {
                    break
                }

                // Safely unwrap single-element JSON array to a valid JS string literal
                let jsDetailExpr = "(\(escapedDetailArr))[0]"
                let js = "document.dispatchEvent(new CustomEvent(\"\(cmdEvent)\", { detail: \(jsDetailExpr) }));"

                _ = try? await webView.evaluateJavaScript(js, in: nil, in: .defaultClient)

                // Pacing: 400–460 ms between requests (within 350–500 ms target)
                let paceMs: UInt64 = page == 0 ? 450 : 400
                try? await Task.sleep(for: .milliseconds(paceMs))

                if Task.isCancelled || self.paginationGeneration != myGen { break }

                let gotNewChunk = self.paginationChunksObserved > chunksBefore
                let newOldest = self.paginationOldestObservedTS
                let advancedOlder: Bool
                if let newOldest {
                    if let oldestBefore {
                        advancedOlder = newOldest < oldestBefore - 1.0
                    } else {
                        advancedOlder = true
                    }
                } else {
                    advancedOlder = false
                }

                if gotNewChunk && advancedOlder, let newOldest {
                    consecutiveEmptyPages = 0
                    let candidateAnchor = Int64(newOldest.rounded())
                    anchorTime = min(candidateAnchor, max(1, anchorTime - stepSec))
                } else {
                    consecutiveEmptyPages += 1
                    anchorTime = max(1, anchorTime - Int64(offsetSec))
                    if consecutiveEmptyPages >= 3 {
                        break
                    }
                }
            }

            return self.paginationBarsObserved
        }

        self.activePaginationTask = task
        return await task.value
    }

    /// Manually switches the displayed Quotex chart symbol on explicit user tap in Watchlist mode.
    public func switchDisplayedAsset(
        displayName: String,
        symbol: String,
        config: ProtocolConfig
    ) async -> Bool {
        guard let webView else { return false }

        let invocation = """
        if (window.__kairosClientHelper && typeof window.__kairosClientHelper.switchAsset === "function") {
            return await window.__kairosClientHelper.switchAsset(targetDisplayName, targetSymbol, addButtonSelector, searchInputSelector);
        }
        return { switched: false, reason: "Client helper unavailable" };
        """

        do {
            let result = try await webView.callAsyncJavaScript(
                invocation,
                arguments: [
                    "targetDisplayName": displayName,
                    "targetSymbol": symbol,
                    "addButtonSelector": config.assetAddButtonSelector,
                    "searchInputSelector": config.assetSearchInputSelector,
                ],
                in: nil,
                contentWorld: .defaultClient
            )
            if let dict = result as? [String: Any], let switched = dict["switched"] as? Bool {
                return switched
            }
            return false
        } catch {
            CrashAndErrorLogger.shared.log(.warning, category: "WebView", "Asset switch failed: \(error.localizedDescription)")
            return false
        }
    }

    public func startAutoScrollback(targetBars: Int, initialLoadedBars: Int) {
        guard let webView else { return }
        let js = """
        if (window.__kairosClientHelper && typeof window.__kairosClientHelper.startScrollback === "function") {
            window.__kairosClientHelper.startScrollback(targetBars, initialLoadedBars);
        }
        """
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript(
                js,
                arguments: [
                    "targetBars": targetBars,
                    "initialLoadedBars": initialLoadedBars,
                ],
                in: nil,
                contentWorld: .defaultClient
            )
        }
    }

    public func stopAutoScrollback() {
        guard let webView else { return }
        let js = """
        if (window.__kairosClientHelper && typeof window.__kairosClientHelper.stopScrollback === "function") {
            window.__kairosClientHelper.stopScrollback();
        }
        """
        webView.evaluateJavaScript(js, in: nil, in: .defaultClient, completionHandler: nil)
    }

    public func notifyHistoryProgress(count: Int, oldestTs: TimeInterval?) {
        guard let webView else { return }
        let js = """
        if (window.__kairosClientHelper && typeof window.__kairosClientHelper.onHistoryProgress === "function") {
            window.__kairosClientHelper.onHistoryProgress(barCount, oldestTs);
        }
        """
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript(
                js,
                arguments: [
                    "barCount": count,
                    "oldestTs": oldestTs ?? 0.0,
                ],
                in: nil,
                contentWorld: .defaultClient
            )
        }
    }

    public func resetHistoryProgress() {
        guard let webView else { return }
        let js = """
        if (window.__kairosClientHelper && typeof window.__kairosClientHelper.resetHistoryProgress === "function") {
            window.__kairosClientHelper.resetHistoryProgress();
        }
        """
        webView.evaluateJavaScript(js, in: nil, in: .defaultClient, completionHandler: nil)
    }

    public func teardown() {
        cancelActiveHistoryPagination()
        webView?.configuration.userContentController.removeScriptMessageHandler(
            forName: "qxTelemetry",
            contentWorld: .defaultClient
        )
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        onPassiveEvents = nil
        activeSocketIds.removeAll()
        let handles = pipelineLock.withLock { state -> PipelineHandles in
            let copy = state
            state.continuation = nil
            state.consumerTask = nil
            return copy
        }
        handles.continuation?.finish()
        handles.consumerTask?.cancel()
    }

    // MARK: - Telemetry Ingestion

    fileprivate func handleTelemetryBody(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        let monotonicArrival = ServerClockSync.monotonicNowSeconds()

        let isV2 = (dict["v"] as? Int) == 2
        let payloadDict: [String: Any] = isV2 ? ((dict["payload"] as? [String: Any]) ?? [:]) : dict
        let kindRaw = dict["kind"] as? String ?? "unknown"
        let kind = Self.mapFrameKind(kindRaw)
        let socketId = Self.asInt(dict["socketId"]) ?? Self.asInt(payloadDict["socketId"]) ?? 0
        let url = (payloadDict["url"] as? String) ?? (dict["url"] as? String) ?? ""
        let byteLength = Self.asInt(payloadDict["byteLength"]) ?? Self.asInt(dict["byteLength"]) ?? 0
        let truncated = (payloadDict["truncated"] as? Bool) ?? (dict["truncated"] as? Bool) ?? false
        let lifecycleState = (payloadDict["state"] as? String) ?? (dict["state"] as? String)
        let lifecycleCode = Self.asInt(payloadDict["code"]) ?? Self.asInt(dict["code"]) ?? 0
        let eventTag = (payloadDict["eventTag"] as? String)
            ?? (dict["eventTag"] as? String)
            ?? lifecycleState
            ?? kindRaw

        let textPayload: String? = isV2
            ? (payloadDict["text"] as? String)
            : (dict["payload"] as? String)
        let utf8BinaryPayload = (payloadDict["utf8Text"] as? String) ?? (dict["utf8Text"] as? String)
        let base64Payload = (payloadDict["base64"] as? String) ?? (dict["base64"] as? String)

        // Extract tick_batch synchronously into Sendable structs
        let flushMonoSec = Self.asDouble(payloadDict["flushMonoSec"])
        var tickBatchItems: [RawTickBatchItem] = []
        if kind == .tickBatch, let rawTicks = payloadDict["ticks"] as? [[String: Any]] {
            tickBatchItems.reserveCapacity(rawTicks.count)
            for item in rawTicks {
                if let sym = item["symbol"] as? String, !sym.isEmpty,
                   let ts = Self.asDouble(item["ts"]),
                   let price = Self.asDouble(item["price"]),
                   ts.isFinite, ts > 0, price.isFinite, price > 0
                {
                    let capMono = Self.asDouble(item["captureMonoSec"]) ?? (flushMonoSec ?? 0.0)
                    tickBatchItems.append(
                        RawTickBatchItem(
                            symbol: sym,
                            serverTimestamp: ts,
                            price: price,
                            captureMonoSec: capMono
                        )
                    )
                }
            }
        }

        // Extract DOM state snapshot synchronously
        var domSnapshot: DOMStateSnapshot?
        if kind == .domState, let snapDict = payloadDict["snapshot"] as? [String: Any] {
            let modeStr = (snapDict["expiryMode"] as? String)?.lowercased()
            let mode: ExpiryMode? = modeStr == "timer" ? .timer : (modeStr == "time" ? .time : nil)
            domSnapshot = DOMStateSnapshot(
                symbol: snapDict["symbol"] as? String,
                assetLabel: snapDict["assetLabel"] as? String,
                payoutPct: Self.asDouble(snapDict["payoutPct"]),
                expiryMode: mode,
                expiryText: snapDict["expiryText"] as? String,
                durationSec: Self.asInt(snapDict["durationSec"]),
                isDemo: snapDict["isDemo"] as? Bool,
                balanceText: snapDict["balanceText"] as? String,
                crowdCallRatio: Self.asDouble(snapDict["crowdCallRatio"]),
                chartTimeframeSec: Self.asInt(snapDict["chartTimeframeSec"]),
                domLivePrice: Self.asDouble(snapDict["domLivePrice"]),
                candleCountdownSec: Self.asInt(snapDict["candleCountdownSec"])
            )
        }

        let domSentimentAsset = payloadDict["assetLabel"] as? String
        let domSentimentCallRatio = Self.asDouble(payloadDict["crowdCallRatio"])
        let scrollbackStatus = payloadDict["status"] as? String
        let scrollbackDetail = payloadDict["detail"] as? String

        let payloadPreview: String
        if let textPayload {
            payloadPreview = String(textPayload.prefix(512))
        } else if let utf8BinaryPayload, !utf8BinaryPayload.isEmpty {
            payloadPreview = "[binary utf8] \(utf8BinaryPayload.prefix(384))"
        } else if let base64Payload, !base64Payload.isEmpty {
            payloadPreview = "[binary base64] \(base64Payload.prefix(256))"
        } else if kind == .tickBatch {
            payloadPreview = "tick_batch count=\(tickBatchItems.count)"
        } else if let lifecycleState {
            payloadPreview = "state=\(lifecycleState) code=\(lifecycleCode) url=\(url)"
        } else if let scrollbackStatus {
            payloadPreview = "scrollback=\(scrollbackStatus) \(scrollbackDetail ?? "")"
        } else {
            payloadPreview = String(describing: payloadDict).prefix(512).description
        }

        // Throttle observable counter updates to <= 1 Hz to avoid SwiftUI main-thread churn
        rawFramesCapturedCount += 1
        if monotonicArrival - lastFrameCountPublishMono >= 1.0 || rawFramesCapturedCount <= 5 {
            lastFrameCountPublishMono = monotonicArrival
            totalFramesCaptured = rawFramesCapturedCount
            lastSnifferEventTag = eventTag
        }

        // Track active socket IDs accurately for connection status
        if kind == .lifecycle {
            if lifecycleState == "open" {
                activeSocketIds.insert(socketId)
                isConnected = true
            } else if lifecycleState == "close" || lifecycleState == "error" {
                activeSocketIds.remove(socketId)
                isConnected = !activeSocketIds.isEmpty
            }
        } else if kind == .inboundText || kind == .inboundBinary || kind == .tickBatch {
            if socketId > 0 {
                activeSocketIds.insert(socketId)
            }
            if !isConnected { isConnected = true }
        }

        let envelope = RawSnifferEnvelope(
            kind: kind,
            eventTag: eventTag,
            socketId: socketId,
            url: url,
            byteLength: byteLength,
            truncated: truncated,
            monotonicArrivalSec: monotonicArrival,
            textPayload: textPayload,
            utf8BinaryPayload: utf8BinaryPayload,
            base64Payload: base64Payload,
            lifecycleState: lifecycleState,
            lifecycleCode: lifecycleCode,
            tickBatchFlushMonoSec: flushMonoSec,
            tickBatchItems: tickBatchItems,
            domSnapshot: domSnapshot,
            domSentimentAsset: domSentimentAsset,
            domSentimentCallRatio: domSentimentCallRatio,
            scrollbackStatus: scrollbackStatus,
            scrollbackDetail: scrollbackDetail,
            payloadPreview: payloadPreview
        )

        let continuation = pipelineLock.withLock { $0.continuation }
        if let result = continuation?.yield(envelope), case .dropped = result {
            // Protect 45N- FIFO alignment if backpressure ever drops a binary/text frame
            if kind == .inboundText || kind == .inboundBinary {
                let parser = frameParser
                let sid = socketId
                Task { await parser.resetQueue(for: sid) }
            }
        }
    }

    private static func mapFrameKind(_ raw: String) -> CapturedFrameKind {
        switch raw {
        case "ws_text", "ws_inbound_text":
            return .inboundText
        case "ws_binary", "ws_inbound_binary":
            return .inboundBinary
        case "ws_ping_sent":
            return .pingSent
        case "tick_batch":
            return .tickBatch
        case "ws_lifecycle":
            return .lifecycle
        case "dom_state":
            return .domState
        case "scrollback_status":
            return .scrollbackStatus
        case "dom_sentiment_probe":
            return .domSentimentProbe
        case "sniffer_ready":
            return .snifferReady
        default:
            return CapturedFrameKind(rawValue: raw) ?? .unknown
        }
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
        if let s = value as? String { return Int(s) }
        return nil
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        if let url = webView.url {
            currentURL = url
            lastLoadedURL = url
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        CrashAndErrorLogger.shared.log(.warning, category: "WebView", "Navigation failed: \(error.localizedDescription)")
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        let nsErr = error as NSError
        if nsErr.code != NSURLErrorCancelled {
            CrashAndErrorLogger.shared.log(.warning, category: "WebView", "Provisional nav error (\(nsErr.code)): \(error.localizedDescription)")
        }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        jetsamReloadCount += 1
        cancelActiveHistoryPagination()
        activeSocketIds.removeAll()
        isConnected = false
        let parser = frameParser
        Task { await parser.resetAllQueues() }
        CrashAndErrorLogger.shared.log(.warning, category: "WebView", "WebContent process terminated (Jetsam #\(jetsamReloadCount)) — reloading")
        webView.load(URLRequest(url: lastLoadedURL))
    }

    // MARK: - WKUIDelegate (Blocks targetFrame == nil popups from hijacking main trading WKWebView)

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            let blockedURL = navigationAction.request.url?.absoluteString ?? "(unknown)"
            CrashAndErrorLogger.shared.log(.info, category: "WebView", "Blocked popup navigation hijack: \(blockedURL)")
            return nil
        }
        return nil
    }

    @MainActor
    private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
        weak var target: QuotexBridgeController?

        init(target: QuotexBridgeController) {
            self.target = target
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.handleTelemetryBody(message.body)
        }
    }
}
