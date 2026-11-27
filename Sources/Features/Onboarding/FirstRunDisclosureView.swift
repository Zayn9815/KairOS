import SwiftUI

/// Mandatory first-run disclosure gate persisted to `market_candles.sqlite` (`app_meta`).
/// Covers Quotex ToS/account/regional risk, experimental CURRENT_CANDLE repaint risk,
/// and LiveContainer security + required toggle checklist.
public struct FirstRunDisclosureView: View {
    public static let currentDisclosureVersion = "1.3"

    public let thermalState: ProcessInfo.ThermalState
    public let onAccept: () async -> Void

    @State private var ackBrokerAndRegionalRisk = false
    @State private var ackIntrabarRepaintRisk = false
    @State private var ackLiveContainerSecurity = false
    @State private var isSaving = false

    public init(
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        onAccept: @escaping () async -> Void
    ) {
        self.thermalState = thermalState
        self.onAccept = onAccept
    }

    private var canProceed: Bool {
        ackBrokerAndRegionalRisk && ackIntrabarRepaintRisk && ackLiveContainerSecurity && !isSaving
    }

    public var body: some View {
        ZStack {
            SapphireAtmosphereBackground(thermalState: thermalState)

            VStack(spacing: 0) {
                headerSection
                    .padding(.top, 18)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)

                ScrollView {
                    VStack(spacing: 14) {
                        disclosureCard(
                            icon: "exclamationmark.shield.fill",
                            iconColor: ArcticGlassTheme.crimsonPut,
                            title: "1. Quotex ToS, Account & Regional Risk",
                            body: """
                            Unofficial passive WebSocket observation is not endorsed by Quotex and may violate broker Terms of Service or trigger session resets and account restrictions. Binary options carry a high probability of total stake loss and are restricted in multiple jurisdictions. Sideloading removes App Store review, not broker enforcement or iOS runtime limits. Kairos is strictly non-auto-trading and never places trades or mutates outbound order frames. Always start on a Demo account.
                            """,
                            isChecked: $ackBrokerAndRegionalRisk,
                            toggleLabel: "I understand the broker ToS, regional, and financial risks and will start on Demo."
                        )

                        disclosureCard(
                            icon: "waveform.path.ecg",
                            iconColor: ArcticGlassTheme.arcticAmber,
                            title: "2. Experimental Intrabar Entry Mode (CURRENT_CANDLE)",
                            body: """
                            By default, Kairos evaluates strictly closed candles (NEXT_CANDLE) with zero repainting. Enabling CURRENT_CANDLE in Settings evaluates forming 5m/30m/1h candles live (hard-blocked on 1m due to the 30s purchase lockout). Intrabar signals can repaint before candle close and remain shadowOnly until independently clearing Strategy Lab (with real post-open tick checkpoints) and forward Demo gates.
                            """,
                            isChecked: $ackIntrabarRepaintRisk,
                            toggleLabel: "I understand CURRENT_CANDLE signals can repaint and start strictly shadowOnly."
                        )

                        disclosureCard(
                            icon: "lock.square.stack.fill",
                            iconColor: ArcticGlassTheme.arcticCyan,
                            title: "3. LiveContainer Security & Setup Checklist",
                            body: """
                            Guest apps inside LiveContainer do not have hardware inter-guest sandboxing — never install untrusted third-party IPAs alongside a brokerage session. Before trading, open Kairos settings inside LiveContainer and enable both:
                            • "Fix Local Notifications" (required for 7-day SideStore signing alerts)
                            • "Fix File Picker" (required for WAL-safe SQLite backups & CSV exports)
                            """,
                            isChecked: $ackLiveContainerSecurity,
                            toggleLabel: "I understand LiveContainer isolation limits and will enable both required switches."
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                }

                footerActionBar
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
            }
        }
        .preferredColorScheme(.dark)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            KairosWordmarkView(subtitle: "v\(Self.currentDisclosureVersion)")
            Text("Mandatory Risk & Runtime Disclosure")
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
            Text("Persisted to market_candles.sqlite. Review and acknowledge all three items to continue.")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func disclosureCard(
        icon: String,
        iconColor: Color,
        title: String,
        body: String,
        isChecked: Binding<Bool>,
        toggleLabel: String
    ) -> some View {
        ArcticGlassCard(
            cornerRadius: 18,
            thermalState: thermalState,
            accentBorder: isChecked.wrappedValue ? ArcticGlassTheme.mintCall : nil
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(iconColor)
                    Text(title)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                }

                Text(body)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()
                    .overlay(ArcticGlassTheme.textSecondary.opacity(0.22))

                Button {
                    isChecked.wrappedValue.toggle()
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: isChecked.wrappedValue ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(
                                isChecked.wrappedValue
                                    ? ArcticGlassTheme.mintCall
                                    : ArcticGlassTheme.textSecondary
                            )
                        Text(toggleLabel)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var footerActionBar: some View {
        Button {
            guard canProceed else { return }
            isSaving = true
            Task {
                await onAccept()
                isSaving = false
            }
        } label: {
            HStack(spacing: 10) {
                if isSaving {
                    ProgressView()
                        .tint(ArcticGlassTheme.canvasTop)
                } else {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 16, weight: .bold))
                }
                Text("I Understand — Launch Kairos (Demo First)")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .foregroundStyle(canProceed ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textSecondary)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        canProceed
                            ? AnyShapeStyle(ArcticGlassTheme.callMintCyanGradient)
                            : AnyShapeStyle(ArcticGlassTheme.flatThermalSurface)
                    )
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        canProceed ? ArcticGlassTheme.mintCall : ArcticGlassTheme.textSecondary.opacity(0.3),
                        lineWidth: 1.0
                    )
            }
        }
        .disabled(!canProceed)
        .buttonStyle(.plain)
    }
}
