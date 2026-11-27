import SwiftUI

/// Static-stroke circular gauge for Setup Quality (0–100) and OTC Toxic Radar (0–100).
/// Contains zero idle or repeating animations to conserve battery on-device.
public struct ScoreRingGaugeView: View {
    public enum Mode: Sendable {
        /// Higher score is better (>= 75 mint-cyan, 50..<75 amber, < 50 slate/crimson).
        case setupQuality
        /// Higher score is more toxic (< 35 mint-cyan Clean, 35..<65 amber Caution, >= 65 crimson Toxic).
        case toxicRadar
    }

    public let score: Double
    public let mode: Mode
    public let diameter: CGFloat
    public let lineWidth: CGFloat
    public let caption: String?

    public init(
        score: Double,
        mode: Mode = .setupQuality,
        diameter: CGFloat = 46,
        lineWidth: CGFloat = 4.5,
        caption: String? = nil
    ) {
        self.score = score
        self.mode = mode
        self.diameter = diameter
        self.lineWidth = lineWidth
        self.caption = caption
    }

    private var clampedScore: Double {
        score.isFinite ? max(0.0, min(100.0, score)) : 0.0
    }

    private var progress: CGFloat {
        CGFloat(clampedScore / 100.0)
    }

    private var strokeColors: [Color] {
        switch mode {
        case .setupQuality:
            if clampedScore >= 75 {
                return [ArcticGlassTheme.arcticCyan, ArcticGlassTheme.mintCall]
            } else if clampedScore >= 50 {
                return [ArcticGlassTheme.arcticAmber, ArcticGlassTheme.arcticCyan]
            } else {
                return [ArcticGlassTheme.textSecondary, ArcticGlassTheme.crimsonPut]
            }
        case .toxicRadar:
            if clampedScore >= 65 {
                return [ArcticGlassTheme.crimsonPut, Color(hex: 0xFF7B54)]
            } else if clampedScore >= 35 {
                return [ArcticGlassTheme.arcticAmber, Color(hex: 0xFFDA5B)]
            } else {
                return [ArcticGlassTheme.arcticCyan, ArcticGlassTheme.mintCall]
            }
        }
    }

    private var accessibilityTitle: String {
        switch mode {
        case .setupQuality:
            return "Setup quality \(Int(clampedScore.rounded())) out of 100"
        case .toxicRadar:
            return "OTC Toxic Radar \(Int(clampedScore.rounded())) out of 100"
        }
    }

    public var body: some View {
        VStack(spacing: 2) {
            ZStack {
                Circle()
                    .stroke(ArcticGlassTheme.textSecondary.opacity(0.20), lineWidth: lineWidth)

                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: strokeColors),
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(360)
                        ),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))

                Text("\(Int(clampedScore.rounded()))")
                    .font(.system(size: max(10, diameter * 0.30), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(ArcticGlassTheme.textPrimary)
            }
            .frame(width: diameter, height: diameter)

            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
    }
}
