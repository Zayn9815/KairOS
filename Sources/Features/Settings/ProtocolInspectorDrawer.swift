import SwiftUI
import UIKit

/// Arctic Glass inspector sheet for the Day-1 iPhone Protocol Spike (Demo account in LiveContainer),
/// per-selected-pair tick source diagnostics, and hot-editable `ProtocolConfig`.
public struct ProtocolInspectorDrawer: View {
    public enum InspectorTab: String, CaseIterable, Identifiable {
        case sniffer = "Sniffer"
        case spike = "Day-1 Spike"
        case config = "Config & Sources"

        public var id: String { rawValue }
    }

    private static let frameFilterTags = [
        "All",
        "instruments/list",
        "settings/apply",
        "depth",
        "history/load",
        "orders",
        "451-",
        "dom_sentiment",
    ]

    public let protocolConfigStore: ProtocolConfigStore
    public let marketDataStore: MarketDataStore
    public let thermalState: ProcessInfo.ThermalState
    public let onConfigUpdated: ((ProtocolConfig) -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: InspectorTab = .sniffer
    @State private var selectedFilter: String = "All"
    @State private var frames: [CapturedRawFrame] = []
    @State private var totalObserved: Int = 0
    @State private var expandedFrameID: UUID?

    @State private var checklist: [Day1SpikeCheckID: Day1SpikeCheckEntry] = [:]
    @State private var pairTickStatuses: [PairTickSourceStatus] = []
    @State private var selectedPairs: [SelectedPairConfig] = []

    @State private var editableConfig: ProtocolConfig = .default
    @State private var mirrorHostsText: String = ""
    @State private var statusBanner: String?
    @State private var copiedReportToast = false

    public init(
        protocolConfigStore: ProtocolConfigStore,
        marketDataStore: MarketDataStore,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        onConfigUpdated: ((ProtocolConfig) -> Void)? = nil
    ) {
        self.protocolConfigStore = protocolConfigStore
        self.marketDataStore = marketDataStore
        self.thermalState = thermalState
        self.onConfigUpdated = onConfigUpdated
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)

                VStack(spacing: 12) {
                    Picker("Inspector Section", selection: $selectedTab) {
                        ForEach(InspectorTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    if let statusBanner {
                        Text(statusBanner)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.mintCall)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(ArcticGlassTheme.flatThermalSurface))
                    }

                    switch selectedTab {
                    case .sniffer:
                        snifferFeedSection
                    case .spike:
                        day1ChecklistSection
                    case .config:
                        configAndSourcesSection
                    }
                }
            }
            .navigationTitle("Protocol Inspector")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            Task { await copyDiagnosticReport() }
                        } label: {
                            Image(systemName: copiedReportToast ? "checkmark.circle.fill" : "doc.on.doc")
                                .foregroundStyle(copiedReportToast ? ArcticGlassTheme.mintCall : ArcticGlassTheme.textPrimary)
                        }
                        Button("Done") { dismiss() }
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                            .fontWeight(.semibold)
                    }
                }
            }
            .task {
                await refreshAll()
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Tab 1: Passive WS Sniffer Feed

    private var snifferFeedSection: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.frameFilterTags, id: \.self) { tag in
                        let isSelected = selectedFilter == tag
                        Button {
                            selectedFilter = tag
                            Task { await reloadFramesOnly() }
                        } label: {
                            Text(tag)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(isSelected ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(
                                        isSelected ? ArcticGlassTheme.chipCyan : ArcticGlassTheme.flatThermalSurface
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            HStack {
                Text("Buffered: \(frames.count)  •  Total Observed: \(totalObserved)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                Spacer()
                Button("Clear") {
                    Task {
                        await protocolConfigStore.clearCapturedFrames()
                        await reloadFramesOnly()
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.crimsonPut)
            }
            .padding(.horizontal, 16)

            if frames.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 28))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Text("No passive frames captured yet")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Text("Open Quotex Demo in the Deck tab; inbound WebSocket frames mirror here read-only.")
                        .font(.system(size: 12))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(frames) { frame in
                            frameRow(frame)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 20)
                }
            }
        }
    }

    private func frameRow(_ frame: CapturedRawFrame) -> some View {
        let isExpanded = expandedFrameID == frame.id
        return ArcticGlassCard(cornerRadius: 14, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(frame.eventTag)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(tagColor(for: frame))
                        .lineLimit(1)
                    Spacer()
                    Text("\(frame.byteLength) B")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Text(frame.kind.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(ArcticGlassTheme.canvasTop.opacity(0.8)))
                }

                Text(frame.payloadPreview)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(ArcticGlassTheme.textPrimary.opacity(0.92))
                    .lineLimit(isExpanded ? 40 : 2)
                    .textSelection(.enabled)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                expandedFrameID = isExpanded ? nil : frame.id
            }
        }
    }

    private func tagColor(for frame: CapturedRawFrame) -> Color {
        let lower = frame.eventTag.lowercased()
        if lower.contains("instruments") || lower.contains("settings") {
            return ArcticGlassTheme.mintCall
        }
        if lower.contains("depth") || lower.contains("sentiment") {
            return ArcticGlassTheme.arcticAmber
        }
        if lower.contains("order") {
            return ArcticGlassTheme.crimsonPut
        }
        return ArcticGlassTheme.arcticCyan
    }

    // MARK: - Tab 2: Day-1 Spike Checklist (a)-(g)

    private var day1ChecklistSection: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(Day1SpikeCheckID.allCases) { checkID in
                    let entry = checklist[checkID] ?? Day1SpikeCheckEntry()
                    day1CheckCard(checkID: checkID, entry: entry)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 24)
        }
    }

    private func day1CheckCard(checkID: Day1SpikeCheckID, entry: Day1SpikeCheckEntry) -> some View {
        ArcticGlassCard(
            cornerRadius: 16,
            thermalState: thermalState,
            accentBorder: statusColor(entry.status)
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(checkID.title)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Spacer()
                    statusCycleButton(checkID: checkID, current: entry)
                }

                Text(checkID.detailPrompt)
                    .font(.system(size: 12))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                TextField(
                    "Record live Demo observation...",
                    text: Binding(
                        get: { checklist[checkID]?.notes ?? "" },
                        set: { newText in
                            var updated = checklist[checkID] ?? Day1SpikeCheckEntry()
                            updated.notes = newText
                            checklist[checkID] = updated
                            Task {
                                try? await protocolConfigStore.updateDay1Check(
                                    checkID,
                                    status: updated.status,
                                    notes: newText
                                )
                            }
                        }
                    ),
                    axis: .vertical
                )
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(ArcticGlassTheme.canvasTop.opacity(0.65)))
            }
        }
    }

    private func statusCycleButton(checkID: Day1SpikeCheckID, current: Day1SpikeCheckEntry) -> some View {
        Button {
            let next: Day1SpikeCheckStatus
            switch current.status {
            case .untested: next = .verified
            case .verified: next = .blockedOrUnsupported
            case .blockedOrUnsupported: next = .untested
            }
            var updated = current
            updated.status = next
            checklist[checkID] = updated
            Task {
                try? await protocolConfigStore.updateDay1Check(checkID, status: next, notes: updated.notes)
            }
        } label: {
            Text(statusLabel(current.status))
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(ArcticGlassTheme.canvasTop)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(statusColor(current.status)))
        }
        .buttonStyle(.plain)
    }

    private func statusLabel(_ status: Day1SpikeCheckStatus) -> String {
        switch status {
        case .untested: return "UNTESTED"
        case .verified: return "VERIFIED"
        case .blockedOrUnsupported: return "BLOCKED"
        }
    }

    private func statusColor(_ status: Day1SpikeCheckStatus) -> Color {
        switch status {
        case .untested: return ArcticGlassTheme.textSecondary
        case .verified: return ArcticGlassTheme.mintCall
        case .blockedOrUnsupported: return ArcticGlassTheme.crimsonPut
        }
    }

    // MARK: - Tab 3: Selected-Pair Tick Sources & Hot-Editable ProtocolConfig

    private var configAndSourcesSection: some View {
        ScrollView {
            VStack(spacing: 12) {
                selectedPairTickSourceCard
                mirrorsAndColumnsCard
                verifiedExpirySlotsCard
                experimentalTogglesCard

                HStack(spacing: 12) {
                    Button {
                        Task { await saveEditedConfig() }
                    } label: {
                        Text("Save Protocol Config")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .foregroundStyle(ArcticGlassTheme.canvasTop)
                            .background(RoundedRectangle(cornerRadius: 14).fill(ArcticGlassTheme.callMintCyanGradient))
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task {
                            if let defaults = try? await protocolConfigStore.resetConfigToDefaults() {
                                editableConfig = defaults
                                mirrorHostsText = defaults.mirrorHosts.joined(separator: ", ")
                                onConfigUpdated?(defaults)
                                statusBanner = "Reset to defaults"
                            }
                        }
                    } label: {
                        Text("Reset")
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                            .foregroundStyle(ArcticGlassTheme.crimsonPut)
                            .background(RoundedRectangle(cornerRadius: 14).fill(ArcticGlassTheme.flatThermalSurface))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 28)
        }
    }

    private var selectedPairTickSourceCard: some View {
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Selected-Pair Tick Sources")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textPrimary)

                if pairTickStatuses.isEmpty && selectedPairs.isEmpty {
                    Text("Focus Mode active: observing whichever chart symbol Quotex streams passively.")
                        .font(.system(size: 12))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                } else {
                    ForEach(pairTickStatuses) { status in
                        HStack {
                            Text(status.displayName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                            Text(status.marketKind.displayLabel)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                            Spacer()
                            tickSourcePill(status.source)
                            Text("\(status.tickCount)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private func tickSourcePill(_ source: DiagnosticTickSourceBadge) -> some View {
        let color: Color
        switch source {
        case .sniffer: color = ArcticGlassTheme.mintCall
        case .derivReference: color = ArcticGlassTheme.arcticAmber
        case .relay: color = ArcticGlassTheme.arcticCyan
        case .parked: color = ArcticGlassTheme.textSecondary
        }
        return Text(source.rawValue)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.16)))
    }

    private var mirrorsAndColumnsCard: some View {
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Mirrors & instruments/list Column Indices")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textPrimary)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Mirror Hosts (comma-separated)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    TextField("qxbroker.com, market-qx.pro", text: $mirrorHostsText)
                        .font(.system(size: 12, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(ArcticGlassTheme.canvasTop.opacity(0.7)))
                }

                Stepper("Active Mirror Index: \(editableConfig.activeMirrorIndex)", value: $editableConfig.activeMirrorIndex, in: 0...max(0, editableConfig.mirrorHosts.count - 1))
                    .font(.system(size: 12, weight: .medium))

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                Stepper("Symbol Index (i[1]): \(editableConfig.colSymbol)", value: $editableConfig.colSymbol, in: 0...40)
                    .font(.system(size: 12, design: .monospaced))
                Stepper("Display Name (i[2]): \(editableConfig.colDisplayName)", value: $editableConfig.colDisplayName, in: 0...40)
                    .font(.system(size: 12, design: .monospaced))
                Stepper("Standard Payout (i[5]): \(editableConfig.colStandardPayout)", value: $editableConfig.colStandardPayout, in: 0...40)
                    .font(.system(size: 12, design: .monospaced))
                Stepper("Is Open Flag (i[14]): \(editableConfig.colIsOpen)", value: $editableConfig.colIsOpen, in: 0...40)
                    .font(.system(size: 12, design: .monospaced))
                Stepper("Turbo Payout (i[18]): \(editableConfig.colTurboPayout)", value: $editableConfig.colTurboPayout, in: 0...40)
                    .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private var verifiedExpirySlotsCard: some View {
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Runtime Verified Expiry Slots (TIME Mode)")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                Text("Unverified horizons fall back deterministically to the nearest checked slot (tie-breaking longer).")
                    .font(.system(size: 11))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 8)], spacing: 8) {
                    ForEach(ExpiryHorizon.allCases, id: \.self) { slot in
                        let enabled = editableConfig.verifiedExpirySlots.contains(slot)
                        Button {
                            if enabled {
                                if editableConfig.verifiedExpirySlots.count > 1 {
                                    editableConfig.verifiedExpirySlots.remove(slot)
                                }
                            } else {
                                editableConfig.verifiedExpirySlots.insert(slot)
                            }
                        } label: {
                            Text(slot.displayLabel)
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .foregroundStyle(enabled ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textSecondary)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(enabled ? ArcticGlassTheme.chipCyan : ArcticGlassTheme.canvasTop.opacity(0.65))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var experimentalTogglesCard: some View {
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState, accentBorder: ArcticGlassTheme.arcticAmber) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Experimental Protocol Toggles (All Off by Default)")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.arcticAmber)

                Toggle("Market-Data Subscriptions (OTC Watchlist)", isOn: $editableConfig.enableExperimentalMarketDataSubscriptions)
                    .font(.system(size: 12, weight: .medium))
                    .tint(ArcticGlassTheme.arcticAmber)

                Toggle("Background Socket Relay Handoff", isOn: $editableConfig.enableExperimentalBackgroundRelay)
                    .font(.system(size: 12, weight: .medium))
                    .tint(ArcticGlassTheme.arcticAmber)

                Toggle("Intrabar Entry Mode (CURRENT_CANDLE)", isOn: $editableConfig.enableExperimentalCurrentCandle)
                    .font(.system(size: 12, weight: .medium))
                    .tint(ArcticGlassTheme.arcticAmber)
            }
        }
    }

    // MARK: - Async Actions

    private func refreshAll() async {
        await reloadFramesOnly()
        if let loadedConfig = try? await protocolConfigStore.loadConfig() {
            editableConfig = loadedConfig
            mirrorHostsText = loadedConfig.mirrorHosts.joined(separator: ", ")
        }
        if let loadedChecklist = try? await protocolConfigStore.loadDay1Checklist() {
            checklist = loadedChecklist
        }
        pairTickStatuses = await protocolConfigStore.allPairTickStatuses()
        if let pairs = try? await marketDataStore.loadSelectedPairs() {
            selectedPairs = pairs
        }
    }

    private func reloadFramesOnly() async {
        frames = await protocolConfigStore.recentFrames(matchingEventFilter: selectedFilter)
        let stats = await protocolConfigStore.frameStats()
        totalObserved = stats.totalObserved
    }

    private func saveEditedConfig() async {
        let parsedHosts = mirrorHostsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !parsedHosts.isEmpty {
            editableConfig.mirrorHosts = parsedHosts
        }
        do {
            try await protocolConfigStore.saveConfig(editableConfig)
            onConfigUpdated?(editableConfig)
            statusBanner = "Saved ProtocolConfig to market_candles.sqlite"
        } catch {
            statusBanner = "Save error: \(error.localizedDescription)"
        }
    }

    private func copyDiagnosticReport() async {
        if let report = try? await protocolConfigStore.exportDiagnosticReport() {
            UIPasteboard.general.string = report
            copiedReportToast = true
            statusBanner = "Copied Day-1 Spike report to clipboard"
        }
    }
}
