import SwiftUI

/// Arctic Glass & Sapphire visual tokens engineered for high-contrast glanceability,
/// thermal discipline, and zero idle animation overhead.
public enum ArcticGlassTheme {
    // MARK: - Sapphire Atmosphere Canvas
    public static let canvasTop = Color(hex: 0x050F20)
    public static let canvasMid = Color(hex: 0x0B2242)
    public static let canvasBottom = Color(hex: 0x0E3356)
    public static let canvasAmbientGlow = Color(hex: 0x1988B8).opacity(0.14)
    public static let flatThermalCanvas = Color(hex: 0x061326)
    public static let flatThermalSurface = Color(hex: 0x0D1F38)
    public static let cardSurfaceFill = Color(hex: 0x0B1E38).opacity(0.62)

    // MARK: - Semantic Glow & Status Palette
    public static let mintCall = Color(hex: 0x1EF5A8)
    public static let arcticCyan = Color(hex: 0x29D6FF)
    public static let chipCyan = Color(hex: 0x3CE3FF)
    public static let crimsonPut = Color(hex: 0xFF4D5E)
    public static let arcticAmber = Color(hex: 0xFFB020)
    public static let violetAccent = Color(hex: 0x7B6CFF)

    // MARK: - Typography
    public static let textPrimary = Color(hex: 0xF4F9FF)
    public static let textSecondary = Color(hex: 0x8FB3D4)

    // MARK: - Gradients & Hairlines
    public static var sapphireAtmosphereGradient: LinearGradient {
        LinearGradient(
            colors: [canvasTop, canvasMid, canvasBottom],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public static var callMintCyanGradient: LinearGradient {
        LinearGradient(
            colors: [mintCall, arcticCyan],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public static var secondaryBadgeHairline: LinearGradient {
        LinearGradient(
            colors: [violetAccent.opacity(0.85), arcticCyan.opacity(0.85)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public static var specularHairlineGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 140.0 / 255.0, green: 225.0 / 255.0, blue: 1.0, opacity: 0.30),
                Color.white.opacity(0.06),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public static func isFlatFallbackRequired(
        thermalState: ProcessInfo.ThermalState,
        reduceTransparency: Bool
    ) -> Bool {
        reduceTransparency || thermalState == .serious || thermalState == .critical
    }
}

public extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

/// Full-bleed dark oceanic sapphire background for non-WebView tabs, automatically
/// flattening to solid `#061326` under `.serious`/`.critical` thermal states or Reduce Transparency.
public struct SapphireAtmosphereBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    public let thermalState: ProcessInfo.ThermalState

    public init(thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) {
        self.thermalState = thermalState
    }

    public var body: some View {
        ZStack {
            if ArcticGlassTheme.isFlatFallbackRequired(
                thermalState: thermalState,
                reduceTransparency: reduceTransparency
            ) {
                ArcticGlassTheme.flatThermalCanvas
            } else {
                ArcticGlassTheme.sapphireAtmosphereGradient
                RadialGradient(
                    colors: [ArcticGlassTheme.canvasAmbientGlow, .clear],
                    center: .top,
                    startRadius: 16,
                    endRadius: 360
                )
            }
        }
        .ignoresSafeArea()
    }
}

/// Crisp tracked `KAIROS` header wordmark with optional subtle subtitle badge.
public struct KairosWordmarkView: View {
    public let subtitle: String?

    public init(subtitle: String? = nil) {
        self.subtitle = subtitle
    }

    public var body: some View {
        HStack(spacing: 8) {
            Text("KAIROS")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .tracking(3.0)
                .foregroundStyle(
                    LinearGradient(
                        colors: [ArcticGlassTheme.textPrimary, ArcticGlassTheme.arcticCyan],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(ArcticGlassTheme.flatThermalSurface.opacity(0.85)))
                    .overlay(Capsule().stroke(ArcticGlassTheme.secondaryBadgeHairline, lineWidth: 0.8))
            }
        }
    }
}

/// Frosted Arctic Glass card container with 1 px specular hairline border and thermal fallback.
public struct ArcticGlassCard<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    public let cornerRadius: CGFloat
    public let thermalState: ProcessInfo.ThermalState
    public let accentBorder: Color?
    @ViewBuilder public let content: () -> Content

    public init(
        cornerRadius: CGFloat = 18,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        accentBorder: Color? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.thermalState = thermalState
        self.accentBorder = accentBorder
        self.content = content
    }

    public var body: some View {
        let flat = ArcticGlassTheme.isFlatFallbackRequired(
            thermalState: thermalState,
            reduceTransparency: reduceTransparency
        )
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        content()
            .padding(14)
            .background {
                if flat {
                    shape.fill(ArcticGlassTheme.flatThermalSurface)
                } else {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(shape.fill(ArcticGlassTheme.cardSurfaceFill))
                }
            }
            .overlay {
                if let accentBorder {
                    shape.stroke(accentBorder.opacity(0.75), lineWidth: 1.0)
                } else {
                    shape.stroke(ArcticGlassTheme.specularHairlineGradient, lineWidth: 1.0)
                }
            }
    }
}
