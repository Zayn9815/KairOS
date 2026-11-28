import Foundation
import Observation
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

/// `@MainActor` owner of the single persistent Quotex `WKWebView`.
///
/// Crash-Proof LiveContainer / iOS 26 Lifecycle:
/// - Does NOT instantiate `WKWebView` during `KairosApp.init()` (before `UIWindowScene` exists).
/// - Creates `WKWebView` lazily inside `makeOrReuseWebView()` called strictly from
///   `UIViewRepresentable.makeUIView(context:) -> WKWebView`, returning `WKWebView` directly
///   with zero wrapper `UIView` reparenting.
/// - Implements both `WKNavigationDelegate` and `WKUIDelegate`.
/// - Injects strictly read-only `WebSocketSniffer.js` in `WKContentWorld.page` and
///   `AssetSwitchHelper.js` in `WKContentWorld.defaultClient` (exposing zero globals in `.page`).
/// - Serializes all `qxTelemetry` frames through a `.bufferingOldest(1024)` `AsyncStream`
///   consumed on a single detached worker to preserve `45N-` FIFO ordering.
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

    private let protocolConfigStore: ProtocolConfigStore
    private let frameParser: QuotexFrameParser
    private var onPassiveEvents: (@MainActor ([QXPassiveEvent]) -> Void)?
    private var lastLoadedURL: URL
    @ObservationIgnored private var activeSocketIds: Set<Int> = []
    @ObservationIgnored private var rawFramesCapturedCount: Int = 0
    @ObservationIgnored private var lastFrameCountPublishMono: Double = 0.0
    @ObservationIgnored private nonisolated(unsafe) var streamContinuation: AsyncStream<RawSnifferEnvelope>.Continuation?
    @ObservationIgnored private nonisolated(unsafe) var consumerTask: Task<Void, Never>?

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
        streamContinuation?.finish()
        consumerTask?.cancel()
    }

    private func startSerialConsumerPipeline() {
        let (stream, continuation) = AsyncStream<RawSnifferEnvelope>.makeStream(
            bufferingPolicy: .bufferingOldest(1024)
        )
        self.streamContinuation = continuation

        let configStore = protocolConfigStore
        let parser = frameParser

        self.consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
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
                    if env.truncated {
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
                        self?.onPassiveEvents?(eventsToDeliver)
                    }
                }
            }
        }
    }

    /// Lazily constructs the single persistent `WKWebView` strictly inside `makeUIView`
    /// once UIKit's `UIWindowScene` is active.
    public func makeOrReuseWebView() -> WKWebView {
        if let existing = webView {
            return existing
        }

        let userContentController = WKUserContentController()
        let weakProxy = WeakScriptMessageProxy(target: self)
        userContentController.add(weakProxy, contentWorld: .page, name: "qxTelemetry")
        userContentController.add(weakProxy, contentWorld: .defaultClient, name: "qxTelemetry")

        if let scriptURL = Bundle.main.url(forResource: "WebSocketSniffer", withExtension: "js"),
           let source = try? String(contentsOf: scriptURL, encoding: .utf8)
        {
            let snifferScript = WKUserScript(
                source: source,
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
        webView?.configuration.userContentController.removeScriptMessageHandler(
            forName: "qxTelemetry",
            contentWorld: .page
        )
        webView?.configuration.userContentController.removeScriptMessageHandler(
            forName: "qxTelemetry",
            contentWorld: .defaultClient
        )
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        onPassiveEvents = nil
        activeSocketIds.removeAll()
        streamContinuation?.finish()
        streamContinuation = nil
        consumerTask?.cancel()
        consumerTask = nil
    }

    // MARK: - Telemetry Ingestion

    fileprivate func handleTelemetryBody(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        let monotonicArrival = ServerClockSync.monotonicNowSeconds()

        let isV2 = (dict["v"] as? Int) == 2
        let payloadDict: [String: Any] = isV2 ? ((dict["payload"] as? [String: Any]) ?? [:]) : dict
        let kindRaw = dict["kind"] as? String ?? "unknown"
        let kind = Self.mapFrameKind(kindRaw)
        let socketId = (dict["socketId"] as? Int) ?? (payloadDict["socketId"] as? Int) ?? 0
        let url = (payloadDict["url"] as? String) ?? (dict["url"] as? String) ?? ""
        let byteLength = (payloadDict["byteLength"] as? Int) ?? (dict["byteLength"] as? Int) ?? 0
        let truncated = (payloadDict["truncated"] as? Bool) ?? (dict["truncated"] as? Bool) ?? false
        let lifecycleState = (payloadDict["state"] as? String) ?? (dict["state"] as? String)
        let lifecycleCode = (payloadDict["code"] as? Int) ?? (dict["code"] as? Int) ?? 0
        let eventTag = (payloadDict["eventTag"] as? String)
            ?? (dict["eventTag"] as? String)
            ?? lifecycleState
            ?? kindRaw

        let textPayload: String? = isV2
            ? (payloadDict["text"] as? String)
            : (dict["payload"] as? String)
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
                durationSec: snapDict["durationSec"] as? Int,
                isDemo: snapDict["isDemo"] as? Bool,
                balanceText: snapDict["balanceText"] as? String,
                crowdCallRatio: Self.asDouble(snapDict["crowdCallRatio"])
            )
        }

        let domSentimentAsset = payloadDict["assetLabel"] as? String
        let domSentimentCallRatio = Self.asDouble(payloadDict["crowdCallRatio"])
        let scrollbackStatus = payloadDict["status"] as? String
        let scrollbackDetail = payloadDict["detail"] as? String

        let payloadPreview: String
        if let textPayload {
            payloadPreview = String(textPayload.prefix(512))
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
        streamContinuation?.yield(envelope)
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
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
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
        activeSocketIds.removeAll()
        isConnected = false
        let parser = frameParser
        Task { await parser.resetAllQueues() }
        CrashAndErrorLogger.shared.log(.warning, category: "WebView", "WebContent process terminated (Jetsam #\(jetsamReloadCount)) — reloading")
        webView.load(URLRequest(url: lastLoadedURL))
    }

    // MARK: - WKUIDelegate (Prevents popup navigation crashes inside Quotex)

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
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
