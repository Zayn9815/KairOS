import SwiftUI
import UIKit

/// Dedicated Arctic Glass viewer for persistent Crash Reports (`last_crash_report.txt`)
/// and live runtime Error/Event logs (`kairos_error_log.txt`) with 1-tap Copy & Share.
public struct CrashLogViewerView: View {
    public let thermalState: ProcessInfo.ThermalState

    @Environment(\.dismiss) private var dismiss
    @State private var selectedFilter: LogSeverity? = nil
    @State private var copiedBanner = false

    private var logger: CrashAndErrorLogger { CrashAndErrorLogger.shared }

    public init(thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) {
        self.thermalState = thermalState
    }

    private var filteredEntries: [AppLogEntry] {
        guard let selectedFilter else { return logger.entries }
        return logger.entries.filter { $0.severity == selectedFilter }
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)

                ScrollView {
                    VStack(spacing: 12) {
                        if copiedBanner {
                            Text("Copied full crash & error log to clipboard!")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(ArcticGlassTheme.mintCall)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(ArcticGlassTheme.flatThermalSurface))
                        }

                        // Previous Crash Report Card
                        ArcticGlassCard(
                            cornerRadius: 18,
                            thermalState: thermalState,
                            accentBorder: logger.previousCrashReport != nil ? ArcticGlassTheme.crimsonPut : ArcticGlassTheme.mintCall
                        ) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label(
                                        logger.previousCrashReport != nil ? "Last Captured Crash Report" : "No Crash Report Captured",
                                        systemImage: logger.previousCrashReport != nil ? "exclamationmark.triangle.fill" : "checkmark.shield.fill"
                                    )
                                    .font(.system(size: 14, weight: .bold, design: .rounded))
                                    .foregroundStyle(logger.previousCrashReport != nil ? ArcticGlassTheme.crimsonPut : ArcticGlassTheme.mintCall)
                                    Spacer()
                                    if logger.previousCrashReport != nil {
                                        Button("Clear") {
                                            logger.clearCrashReport()
                                        }
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(ArcticGlassTheme.crimsonPut)
                                    }
                                }

                                if let crash = logger.previousCrashReport {
                                    Text(crash)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                                        .textSelection(.enabled)
                                } else {
                                    Text("Uncaught Objective-C exceptions and fatal POSIX signals are automatically saved here before app exit.")
                                        .font(.system(size: 12))
                                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                                }
                            }
                        }

                        // Action Buttons
                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = logger.exportFullDiagnosticBundleText()
                                copiedBanner = true
                            } label: {
                                Label("Copy Full Log", systemImage: "doc.on.doc.fill")
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .foregroundStyle(ArcticGlassTheme.canvasTop)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(ArcticGlassTheme.callMintCyanGradient))
                            }
                            .buttonStyle(.plain)

                            Button {
                                logger.clearRuntimeLogs()
                            } label: {
                                Text("Clear Events")
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .foregroundStyle(ArcticGlassTheme.crimsonPut)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(ArcticGlassTheme.flatThermalSurface))
                            }
                            .buttonStyle(.plain)
                        }

                        // Severity Filter Bar
                        HStack(spacing: 6) {
                            filterChip(title: "All", severity: nil)
                            filterChip(title: "ERROR", severity: .error)
                            filterChip(title: "WARN", severity: .warning)
                            filterChip(title: "INFO", severity: .info)
                            Spacer()
                        }

                        // Live Runtime Log Entries
                        if filteredEntries.isEmpty {
                            ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
                                Text("No runtime events matching this filter.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                        } else {
                            LazyVStack(spacing: 8) {
                                ForEach(filteredEntries) { entry in
                                    ArcticGlassCard(cornerRadius: 14, thermalState: thermalState) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack {
                                                Text(entry.severity.rawValue)
                                                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                                    .foregroundStyle(severityColor(entry.severity))
                                                Text(entry.category)
                                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(ArcticGlassTheme.arcticCyan)
                                                Spacer()
                                                Text(formatTime(entry.timestamp))
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .monospacedDigit()
                                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                                            }
                                            Text(entry.message)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                                                .textSelection(.enabled)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(14)
                }
            }
            .navigationTitle("Crash & Error Logs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        logger.markCrashReportRead()
                        dismiss()
                    }
                    .foregroundStyle(ArcticGlassTheme.arcticCyan)
                    .fontWeight(.bold)
                }
            }
            .onAppear {
                logger.markCrashReportRead()
            }
        }
        .preferredColorScheme(.dark)
    }

    private func filterChip(title: String, severity: LogSeverity?) -> some View {
        let active = selectedFilter == severity
        return Button {
            selectedFilter = severity
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(active ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(active ? ArcticGlassTheme.chipCyan : ArcticGlassTheme.flatThermalSurface))
        }
        .buttonStyle(.plain)
    }

    private func severityColor(_ severity: LogSeverity) -> Color {
        switch severity {
        case .info: return ArcticGlassTheme.arcticCyan
        case .warning: return ArcticGlassTheme.arcticAmber
        case .error, .crash: return ArcticGlassTheme.crimsonPut
        }
    }

    private func formatTime(_ epoch: TimeInterval) -> String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df.string(from: Date(timeIntervalSince1970: epoch))
    }
}
