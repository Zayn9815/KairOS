import Foundation

// MARK: - Section 9.7 ProtocolConfig Contract

public struct ProtocolConfig: Sendable, Codable, Equatable {
    public var mirrorHosts: [String]
    public var activeMirrorIndex: Int
    /// Default 1 (`instruments/list` symbol column).
    public var colSymbol: Int
    /// Default 2 (`instruments/list` display name column).
    public var colDisplayName: Int
    /// Default 5 (`instruments/list` standard payout column, > 300s).
    public var colStandardPayout: Int
    /// Default 14 (`instruments/list` isOpen boolean column).
    public var colIsOpen: Int
    /// Default 18 (`instruments/list` turbo payout column, <= 300s).
    public var colTurboPayout: Int
    public var assetAddButtonSelector: String
    public var assetSearchInputSelector: String
    public var verifiedExpirySlots: Set<ExpiryHorizon>
    /// Default false — unlocked only if Day-1 Spike check (b) confirms zero session eviction.
    public var enableExperimentalMarketDataSubscriptions: Bool
    /// Default false — unlocked only if Day-1 Spike confirms safe background relay handoff.
    public var enableExperimentalBackgroundRelay: Bool
    /// Default false — enables experimental intrabar evaluation on 5m/30m/1h (never 1m).
    public var enableExperimentalCurrentCandle: Bool

    public static let `default` = ProtocolConfig(
        mirrorHosts: ["qxbroker.com", "quotex.com", "market-qx.pro"],
        activeMirrorIndex: 0,
        colSymbol: 1,
        colDisplayName: 2,
        colStandardPayout: 5,
        colIsOpen: 14,
        colTurboPayout: 18,
        assetAddButtonSelector: "[class*='asset-select__button'], button[class*='plus']",
        assetSearchInputSelector: "input[class*='asset-select__search'], input[type='search']",
        verifiedExpirySlots: ExpiryHorizon.baselineVerifiedSlots,
        enableExperimentalMarketDataSubscriptions: false,
        enableExperimentalBackgroundRelay: false,
        enableExperimentalCurrentCandle: false
    )

    public var activeMirrorHost: String {
        guard mirrorHosts.indices.contains(activeMirrorIndex) else {
            return mirrorHosts.first ?? "qxbroker.com"
        }
        return mirrorHosts[activeMirrorIndex]
    }

    public var activeMirrorURL: URL {
        let host = activeMirrorHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("https://") || host.hasPrefix("http://"), let url = URL(string: host) {
            return url
        }
        return URL(string: "https://\(host)/en/demo-trade") ?? URL(string: "https://qxbroker.com/en/demo-trade")!
    }

    public init(
        mirrorHosts: [String],
        activeMirrorIndex: Int,
        colSymbol: Int,
        colDisplayName: Int,
        colStandardPayout: Int,
        colIsOpen: Int,
        colTurboPayout: Int,
        assetAddButtonSelector: String,
        assetSearchInputSelector: String,
        verifiedExpirySlots: Set<ExpiryHorizon>,
        enableExperimentalMarketDataSubscriptions: Bool,
        enableExperimentalBackgroundRelay: Bool,
        enableExperimentalCurrentCandle: Bool
    ) {
        self.mirrorHosts = mirrorHosts
        self.activeMirrorIndex = activeMirrorIndex
        self.colSymbol = max(0, colSymbol)
        self.colDisplayName = max(0, colDisplayName)
        self.colStandardPayout = max(0, colStandardPayout)
        self.colIsOpen = max(0, colIsOpen)
        self.colTurboPayout = max(0, colTurboPayout)
        self.assetAddButtonSelector = assetAddButtonSelector
        self.assetSearchInputSelector = assetSearchInputSelector
        self.verifiedExpirySlots = verifiedExpirySlots.isEmpty ? ExpiryHorizon.baselineVerifiedSlots : verifiedExpirySlots
        self.enableExperimentalMarketDataSubscriptions = enableExperimentalMarketDataSubscriptions
        self.enableExperimentalBackgroundRelay = enableExperimentalBackgroundRelay
        self.enableExperimentalCurrentCandle = enableExperimentalCurrentCandle
    }
}

// MARK: - Day-1 Protocol Spike Diagnostics Models

public enum CapturedFrameKind: String, Sendable, Codable, Hashable {
    case inboundText = "ws_inbound_text"
    case inboundBinary = "ws_inbound_binary"
    case pingSent = "ws_ping_sent"
    case tickBatch = "tick_batch"
    case lifecycle = "ws_lifecycle"
    case domState = "dom_state"
    case scrollbackStatus = "scrollback_status"
    case domSentimentProbe = "dom_sentiment_probe"
    case snifferReady = "sniffer_ready"
    case unknown = "unknown"
}

public struct CapturedRawFrame: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let kind: CapturedFrameKind
    public let eventTag: String
    public let socketId: Int?
    public let url: String
    public let payloadPreview: String
    public let byteLength: Int
    public let truncated: Bool
    public let monotonicSec: Double
    public let capturedAt: TimeInterval

    public init(
        id: UUID = UUID(),
        kind: CapturedFrameKind,
        eventTag: String,
        socketId: Int? = nil,
        url: String = "",
        payloadPreview: String,
        byteLength: Int,
        truncated: Bool = false,
        monotonicSec: Double,
        capturedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.kind = kind
        self.eventTag = eventTag
        self.socketId = socketId
        self.url = url
        self.payloadPreview = payloadPreview
        self.byteLength = byteLength
        self.truncated = truncated
        self.monotonicSec = monotonicSec
        self.capturedAt = capturedAt
    }
}

public enum DiagnosticTickSourceBadge: String, Sendable, Codable, Equatable {
    case sniffer
    case derivReference
    case relay
    case parked
}

public struct PairTickSourceStatus: Sendable, Equatable, Identifiable {
    public var id: String { symbol }
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let source: DiagnosticTickSourceBadge
    public let lastTickAt: TimeInterval?
    public let tickCount: Int

    public init(
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        source: DiagnosticTickSourceBadge,
        lastTickAt: TimeInterval?,
        tickCount: Int
    ) {
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.source = source
        self.lastTickAt = lastTickAt
        self.tickCount = tickCount
    }
}

/// Seven mandatory Day-1 iPhone Protocol Spike verification checks (Demo account in LiveContainer).
public enum Day1SpikeCheckID: String, Sendable, Codable, CaseIterable, Identifiable {
    case aNonChartTicks = "a"
    case bMarketDataOutboundSafety = "b"
    case cChartPairSwitchFrame = "c"
    case dVerifiedTimeExpirySlots = "d"
    case eHistoryPaginationConstants = "e"
    case fInstrumentsPayoutColumns = "f"
    case gOTCSentimentTelemetry = "g"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .aNonChartTicks:
            return "(a) Non-chart pair tick streaming"
        case .bMarketDataOutboundSafety:
            return "(b) Outbound market-data frame safety"
        case .cChartPairSwitchFrame:
            return "(c) Passive chart-switch event frame"
        case .dVerifiedTimeExpirySlots:
            return "(d) Exact TIME-mode expiry slots"
        case .eHistoryPaginationConstants:
            return "(e) 30m / 1h history/load constants"
        case .fInstrumentsPayoutColumns:
            return "(f) instruments/list i[5] & i[18] indices"
        case .gOTCSentimentTelemetry:
            return "(g) OTC CALL/PUT sentiment source (depth / DOM)"
        }
    }

    public var detailPrompt: String {
        switch self {
        case .aNonChartTicks:
            return "Confirm whether Quotex page WS streams ticks for non-chart pairs or active chart only."
        case .bMarketDataOutboundSafety:
            return "Confirm whether market-data-only frames (instruments/update, history/load) cause zero session eviction."
        case .cChartPairSwitchFrame:
            return "Switch chart symbol in Quotex Demo UI and confirm whether settings/apply or another passive frame fires."
        case .dVerifiedTimeExpirySlots:
            return "Record which TIME expiry slots are live (s60, s120, s180, s300, s600, s900, s1800, s3600)."
        case .eHistoryPaginationConstants:
            return "Capture real 30m/1h history/load request/response payload keys and offset constants."
        case .fInstrumentsPayoutColumns:
            return "Verify instruments/list standard payment (i[5]) and turbo_payment (i[18]) column indices."
        case .gOTCSentimentTelemetry:
            return "Verify whether OTC trader CALL/PUT sentiment percentages appear in depth WS frames or UI DOM."
        }
    }
}

public enum Day1SpikeCheckStatus: String, Sendable, Codable, CaseIterable {
    case untested
    case verified
    case blockedOrUnsupported
}

public struct Day1SpikeCheckEntry: Sendable, Codable, Equatable {
    public var status: Day1SpikeCheckStatus
    public var notes: String
    public var updatedAt: TimeInterval

    public init(
        status: Day1SpikeCheckStatus = .untested,
        notes: String = "",
        updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.status = status
        self.notes = notes
        self.updatedAt = updatedAt
    }
}

// MARK: - ProtocolConfigStore Actor

/// Persists hot-editable protocol configuration in `market_candles.sqlite`, manages the
/// Day-1 Spike checklist, maintains a bounded 500-frame passive sniffer ring buffer, and
/// tracks per-selected-pair tick source diagnostics.
public actor ProtocolConfigStore {
    public static let defaultFrameRingCapacity = 500
    private static let maxStoredPreviewChars = 4096

    private let marketDataStore: MarketDataStore
    private let maxFrameCapacity: Int

    private var cachedConfig: ProtocolConfig?
    private var frameRingBuffer: [CapturedRawFrame] = []
    private var totalFramesObserved: Int = 0
    private var pairTickStatuses: [String: PairTickSourceStatus] = [:]
    private var checklistCache: [Day1SpikeCheckID: Day1SpikeCheckEntry]?

    public init(
        marketDataStore: MarketDataStore,
        maxFrameCapacity: Int = ProtocolConfigStore.defaultFrameRingCapacity
    ) {
        self.marketDataStore = marketDataStore
        self.maxFrameCapacity = max(10, maxFrameCapacity)
    }

    // MARK: - Hot-Editable ProtocolConfig

    public func loadConfig() async throws -> ProtocolConfig {
        if let cachedConfig {
            return cachedConfig
        }
        let rawJSON = try await marketDataStore.loadRawProtocolConfigJSON()
        // Re-check after suspension so a concurrent saveConfig() is never overwritten
        if let cached = self.cachedConfig {
            return cached
        }
        if let rawJSON,
           let data = rawJSON.data(using: .utf8),
           var decoded = try? JSONDecoder().decode(ProtocolConfig.self, from: data)
        {
            decoded.colSymbol = max(0, decoded.colSymbol)
            decoded.colDisplayName = max(0, decoded.colDisplayName)
            decoded.colStandardPayout = max(0, decoded.colStandardPayout)
            decoded.colIsOpen = max(0, decoded.colIsOpen)
            decoded.colTurboPayout = max(0, decoded.colTurboPayout)
            self.cachedConfig = decoded
            return decoded
        }
        let fallback = ProtocolConfig.default
        self.cachedConfig = fallback
        return fallback
    }

    public func saveConfig(_ config: ProtocolConfig) async throws {
        var sanitized = config
        sanitized.colSymbol = max(0, sanitized.colSymbol)
        sanitized.colDisplayName = max(0, sanitized.colDisplayName)
        sanitized.colStandardPayout = max(0, sanitized.colStandardPayout)
        sanitized.colIsOpen = max(0, sanitized.colIsOpen)
        sanitized.colTurboPayout = max(0, sanitized.colTurboPayout)
        if sanitized.verifiedExpirySlots.isEmpty {
            sanitized.verifiedExpirySlots = ExpiryHorizon.baselineVerifiedSlots
        }
        if sanitized.mirrorHosts.isEmpty {
            sanitized.mirrorHosts = ProtocolConfig.default.mirrorHosts
        }
        if !sanitized.mirrorHosts.indices.contains(sanitized.activeMirrorIndex) {
            sanitized.activeMirrorIndex = 0
        }

        // Update cache immediately before awaiting persistence so concurrent readers see latest state
        self.cachedConfig = sanitized

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(sanitized)
        if let json = String(data: data, encoding: .utf8) {
            try await marketDataStore.saveRawProtocolConfigJSON(json)
        }
    }

    public func resetConfigToDefaults() async throws -> ProtocolConfig {
        let defaults = ProtocolConfig.default
        try await saveConfig(defaults)
        return defaults
    }

    // MARK: - Passive Sniffer Frame Ring Buffer

    public func appendCapturedFrame(_ frame: CapturedRawFrame) {
        totalFramesObserved += 1

        let boundedPreview: String
        let wasTruncated: Bool
        if frame.payloadPreview.count > Self.maxStoredPreviewChars {
            boundedPreview = String(frame.payloadPreview.prefix(Self.maxStoredPreviewChars))
            wasTruncated = true
        } else {
            boundedPreview = frame.payloadPreview
            wasTruncated = frame.truncated
        }

        let stored = CapturedRawFrame(
            id: frame.id,
            kind: frame.kind,
            eventTag: frame.eventTag,
            socketId: frame.socketId,
            url: frame.url,
            payloadPreview: boundedPreview,
            byteLength: frame.byteLength,
            truncated: wasTruncated,
            monotonicSec: frame.monotonicSec,
            capturedAt: frame.capturedAt
        )

        frameRingBuffer.append(stored)
        if frameRingBuffer.count > maxFrameCapacity {
            frameRingBuffer.removeFirst(frameRingBuffer.count - maxFrameCapacity)
        }
    }

    public func recentFrames(matchingEventFilter filter: String? = nil) -> [CapturedRawFrame] {
        let ordered = frameRingBuffer.reversed()
        guard let filter, !filter.isEmpty, filter != "All" else {
            return Array(ordered)
        }
        let needle = filter.lowercased()
        return ordered.filter { frame in
            frame.eventTag.lowercased().contains(needle)
                || frame.kind.rawValue.lowercased().contains(needle)
        }
    }

    public func frameStats() -> (bufferedCount: Int, totalObserved: Int) {
        (frameRingBuffer.count, totalFramesObserved)
    }

    public func clearCapturedFrames() {
        frameRingBuffer.removeAll(keepingCapacity: true)
    }

    // MARK: - Selected-Pair Tick Source Diagnostics

    public func recordPairTick(
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        source: DiagnosticTickSourceBadge,
        at epoch: TimeInterval = Date().timeIntervalSince1970
    ) {
        let previousCount = pairTickStatuses[symbol]?.tickCount ?? 0
        pairTickStatuses[symbol] = PairTickSourceStatus(
            symbol: symbol,
            displayName: displayName,
            marketKind: marketKind,
            source: source,
            lastTickAt: epoch,
            tickCount: previousCount + 1
        )
    }

    public func allPairTickStatuses() -> [PairTickSourceStatus] {
        pairTickStatuses.values.sorted { $0.symbol < $1.symbol }
    }

    // MARK: - Day-1 Spike Checklist Persistence

    public func loadDay1Checklist() async throws -> [Day1SpikeCheckID: Day1SpikeCheckEntry] {
        if let checklistCache {
            return checklistCache
        }
        let raw = try await marketDataStore.getMeta(.day1SpikeChecklistJSON)
        // Re-check after suspension so concurrent updateDay1Check() mutations are preserved
        if let cached = self.checklistCache {
            return cached
        }
        var result: [Day1SpikeCheckID: Day1SpikeCheckEntry] = [:]
        for check in Day1SpikeCheckID.allCases {
            result[check] = Day1SpikeCheckEntry()
        }
        if let raw,
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: Day1SpikeCheckEntry].self, from: data)
        {
            for (k, v) in decoded {
                if let id = Day1SpikeCheckID(rawValue: k) {
                    result[id] = v
                }
            }
        }
        self.checklistCache = result
        return result
    }

    public func updateDay1Check(
        _ id: Day1SpikeCheckID,
        status: Day1SpikeCheckStatus,
        notes: String
    ) async throws {
        _ = try await loadDay1Checklist()
        var current = self.checklistCache ?? Dictionary(
            uniqueKeysWithValues: Day1SpikeCheckID.allCases.map { ($0, Day1SpikeCheckEntry()) }
        )
        current[id] = Day1SpikeCheckEntry(
            status: status,
            notes: notes,
            updatedAt: Date().timeIntervalSince1970
        )
        self.checklistCache = current

        let stringKeyed = Dictionary(uniqueKeysWithValues: current.map { ($0.key.rawValue, $0.value) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(stringKeyed)
        if let json = String(data: data, encoding: .utf8) {
            try await marketDataStore.setMeta(.day1SpikeChecklistJSON, value: json)
        }
    }

    private static func redactSensitiveCredentials(_ input: String) -> String {
        let patterns: [(String, String)] = [
            ("(\"(?:session|ssid|token|cookie|authorization)\"\\s*:\\s*\")[^\"]*(\")", "$1[REDACTED]$2"),
            ("((?:session|ssid|token|cookie|authorization)\\s*[=:]\\s*)[^\\s,;\"'}&]+", "$1[REDACTED]"),
            ("(Bearer\\s+)[A-Za-z0-9._~+/=-]+", "$1[REDACTED]"),
        ]
        var output = input
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: replacement)
            }
        }
        return output
    }

    /// Produces a shareable diagnostic summary of ProtocolConfig, Day-1 Spike checklist,
    /// and the latest captured frames (strictly redacting sensitive credentials).
    public func exportDiagnosticReport() async throws -> String {
        let config = try await loadConfig()
        let checklist = try await loadDay1Checklist()
        let frames = recentFrames()

        var lines: [String] = []
        lines.append("=== KAIROS DAY-1 PROTOCOL SPIKE REPORT ===")
        lines.append("Bundle ID: com.kairos.signal.ios")
        lines.append("Active Mirror: \(config.activeMirrorHost)")
        lines.append("Columns -> symbol:\(config.colSymbol) name:\(config.colDisplayName) std:\(config.colStandardPayout) open:\(config.colIsOpen) turbo:\(config.colTurboPayout)")
        let slots = config.verifiedExpirySlots.sorted().map(\.displayLabel).joined(separator: ", ")
        lines.append("Verified Expiry Slots: [\(slots)]")
        lines.append("Buffered Frames: \(frames.count) / Total Observed: \(totalFramesObserved)")
        lines.append("")
        lines.append("--- Day-1 Checklist (a)-(g) ---")
        for check in Day1SpikeCheckID.allCases {
            let entry = checklist[check] ?? Day1SpikeCheckEntry()
            let noteText = entry.notes.isEmpty ? "(no notes)" : Self.redactSensitiveCredentials(entry.notes)
            lines.append("[\(entry.status.rawValue.uppercased())] \(check.title): \(noteText)")
        }
        lines.append("")
        lines.append("--- Latest 50 Captured Frames ---")
        for frame in frames.prefix(50) {
            let rawSnippet = frame.payloadPreview
                .replacingOccurrences(of: "\n", with: " ")
            let redacted = Self.redactSensitiveCredentials(rawSnippet).prefix(240)
            lines.append("[\(frame.kind.rawValue)] tag=\(frame.eventTag) bytes=\(frame.byteLength) :: \(redacted)")
        }
        return lines.joined(separator: "\n")
    }
}
