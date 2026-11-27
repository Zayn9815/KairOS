import Foundation
import Observation
import WebKit

/// `@MainActor` owner of the single persistent Quotex `WKWebView`.
///
/// Enforces:
/// - Single persistent WebView across the entire app lifecycle (never frozen on tab switches).
/// - `WebSocketSniffer.js` injected at `.atDocumentStart` in `WKContentWorld.page` via a weak
///   `WKScriptMessageHandler` proxy (`qxTelemetry`).
/// - `AssetSwitchHelper.js` executed strictly on manual user tap via `callAsyncJavaScript` in
///   `WKContentWorld.defaultClient` (zero Call/Put clicks, zero stake mutations).
/// - Jetsam recovery via `webViewWebContentProcessDidTerminate(_:)` restoring the last URL/symbol.
/// - Clean `removeScriptMessageHandler(forName: "qxTelemetry", contentWorld: .page)` on teardown.
@MainActor
@Observable
public final class QuotexBridgeController: NSObject, WKNavigationDelegate {
    public private(set) var webView: WKWebView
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

    public init(
        initialURL: URL,
        protocolConfigStore: ProtocolConfigStore,
        frameParser: QuotexFrameParser
    ) {
        self.currentURL = initialURL
        self.lastLoadedURL = initialURL
        self.protocolConfigStore = protocolConfigStore
        self.frameParser = frameParser

        let userContentController = WKUserContentController()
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
        }

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = userContentController
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let wv = WKWebView(frame: .zero, configuration: configuration)
        wv.isOpaque = false
        wv.backgroundColor = UIColor(red: 5.0 / 255.0, green: 15.0 / 255.0, blue: 32.0 / 255.0, alpha: 1.0)
        wv.scrollView.backgroundColor = wv.backgroundColor
        self.webView = wv

        super.init()

        let weakProxy = WeakScriptMessageProxy(target: self)
        userContentController.add(weakProxy, contentWorld: .page, name: "qxTelemetry")
        self.webView.navigationDelegate = self
        self.load(url: initialURL)
    }

    public func setPassiveEventHandler(_ handler: @escaping @MainActor ([QXPassiveEvent]) -> Void) {
        self.onPassiveEvents = handler
    }

    public func load(url: URL) {
        self.currentURL = url
        self.lastLoadedURL = url
        self.webView.load(URLRequest(url: url))
    }

    public func reload() {
        self.webView.load(URLRequest(url: lastLoadedURL))
    }

    /// Manually switches the displayed Quotex chart symbol on explicit user tap in Watchlist mode.
    /// Executes strictly inside `WKContentWorld.defaultClient` using editable selectors.
    public func switchDisplayedAsset(
        displayName: String,
        symbol: String,
        config: ProtocolConfig
    ) async -> Bool {
        guard let scriptURL = Bundle.main.url(forResource: "AssetSwitchHelper", withExtension: "js"),
              let helperSource = try? String(contentsOf: scriptURL, encoding: .utf8)
        else {
            return false
        }

        let invocation = """
        const fn = \(helperSource);
        return await fn(targetDisplayName, targetSymbol, addButtonSelector, searchInputSelector);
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
            return false
        }
    }

    public func teardown() {
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: "qxTelemetry",
            contentWorld: .page
        )
        webView.navigationDelegate = nil
        onPassiveEvents = nil
    }

    // MARK: - Telemetry Ingestion

    fileprivate func handleTelemetryBody(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }

        let kindRaw = dict["kind"] as? String ?? "unknown"
        let kind = CapturedFrameKind(rawValue: kindRaw) ?? .unknown
        let eventTag = dict["eventTag"] as? String ?? (dict["state"] as? String ?? kindRaw)
        let socketId = dict["socketId"] as? Int
        let url = dict["url"] as? String ?? ""
        let byteLength = dict["byteLength"] as? Int ?? 0
        let truncated = dict["truncated"] as? Bool ?? false
        let monotonicArrival = ServerClockSync.monotonicNowSeconds()

        let textPayload = dict["payload"] as? String
        let base64Payload = dict["base64"] as? String
        let lifecycleState = dict["state"] as? String

        let payloadPreview: String
        if let textPayload {
            payloadPreview = textPayload
        } else if let base64Payload {
            payloadPreview = "[binary base64] \(base64Payload.prefix(256))"
        } else if let lifecycleState {
            let code = dict["code"] as? Int ?? 0
            payloadPreview = "state=\(lifecycleState) code=\(code) url=\(url)"
        } else {
            payloadPreview = String(describing: dict)
        }

        self.totalFramesCaptured += 1
        self.lastSnifferEventTag = eventTag
        if kind == .lifecycle {
            if lifecycleState == "open" { self.isConnected = true }
            if lifecycleState == "close" { self.isConnected = false }
        } else if kind == .inboundText || kind == .inboundBinary {
            self.isConnected = true
        }

        let frame = CapturedRawFrame(
            kind: kind,
            eventTag: eventTag,
            socketId: socketId,
            url: url,
            payloadPreview: payloadPreview,
            byteLength: byteLength,
            truncated: truncated,
            monotonicSec: monotonicArrival
        )

        let configStore = protocolConfigStore
        let parser = frameParser

        Task { [weak self] in
            await configStore.appendCapturedFrame(frame)

            var parsedEvents: [QXPassiveEvent] = []
            switch kind {
            case .inboundText:
                if let textPayload {
                    parsedEvents = await parser.parseTextFrame(textPayload, monotonicArrivalSec: monotonicArrival)
                }
            case .inboundBinary:
                if let base64Payload {
                    parsedEvents = await parser.parseBinaryBase64(base64Payload, monotonicArrivalSec: monotonicArrival)
                }
            case .lifecycle:
                if lifecycleState == "close" {
                    await parser.resetQueue()
                }
            default:
                break
            }

            if !parsedEvents.isEmpty {
                await MainActor.run { [weak self] in
                    self?.onPassiveEvents?(parsedEvents)
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate & Jetsam Recovery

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
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        jetsamReloadCount += 1
        isConnected = false
        webView.load(URLRequest(url: lastLoadedURL))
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
