import SwiftUI

/// Dynamic theme facade forwarding legacy Arctic Glass visual tokens to the active
/// WCAG 2.1 AA `KairOSThemeManager.shared.currentPalette` with thermal and OLED zero-blur discipline.
public enum ArcticGlassTheme {
    // MARK: - Canvas & Surfaces (15 color forwarders + additive helpers)
    @MainActor public static var canvasTop: Color { KairOSThemeManager.shared.currentPalette.canvasTop.color }
    @MainActor public static var canvasMid: Color { KairOSThemeManager.shared.currentPalette.canvasMid.color }
    @MainActor public static var canvasBottom: Color { KairOSThemeManager.shared.currentPalette.canvasBottom.color }
    @MainActor public static var canvasAmbientGlow: Color { KairOSThemeManager.shared.currentPalette.canvasAmbientGlow.color }
    @MainActor public static var flatThermalCanvas: Color { KairOSThemeManager.shared.currentPalette.flatThermalCanvas.color }
    @MainActor public static var flatThermalSurface: Color { KairOSThemeManager.shared.currentPalette.flatThermalSurface.color }
    @MainActor public static var cardSurfaceFill: Color { KairOSThemeManager.shared.currentPalette.glassSurface.color }

    // MARK: - Semantic Glow & Status Palette
    @MainActor public static var mintCall: Color { KairOSThemeManager.shared.currentPalette.bullish.color }
    @MainActor public static var arcticCyan: Color { KairOSThemeManager.shared.currentPalette.accent.color }
    @MainActor public static var chipCyan: Color { KairOSThemeManager.shared.currentPalette.accentBright.color }
    @MainActor public static var crimsonPut: Color { KairOSThemeManager.shared.currentPalette.bearish.color }
    @MainActor public static var arcticAmber: Color { KairOSThemeManager.shared.currentPalette.warning.color }
    @MainActor public static var violetAccent: Color { KairOSThemeManager.shared.currentPalette.violet.color }

    // MARK: - Typography
    @MainActor public static var textPrimary: Color { KairOSThemeManager.shared.currentPalette.textPrimary.color }
    @MainActor public static var textSecondary: Color { KairOSThemeManager.shared.currentPalette.textSecondary.color }

    // MARK: - v2 Additive Semantic Tokens
    @MainActor public static var onAccentText: Color { KairOSThemeManager.shared.currentPalette.onAccentText.color }
    @MainActor public static var neutralMuted: Color { KairOSThemeManager.shared.currentPalette.neutral.color }
    @MainActor public static var webViewScrim: Color { KairOSThemeManager.shared.currentPalette.webViewScrim.color }
    @MainActor public static var borderHairline: Color { KairOSThemeManager.shared.currentPalette.border.color }

    // MARK: - Gradients & Hairlines (4 gradient forwarders)
    @MainActor public static var sapphireAtmosphereGradient: LinearGradient {
        KairOSThemeManager.shared.currentPalette.canvasGradient
    }

    @MainActor public static var callMintCyanGradient: LinearGradient {
        KairOSThemeManager.shared.currentPalette.bullishAccentGradient
    }

    @MainActor public static var secondaryBadgeHairline: LinearGradient {
        KairOSThemeManager.shared.currentPalette.secondaryHairlineGradient
    }

    @MainActor public static var specularHairlineGradient: LinearGradient {
        KairOSThemeManager.shared.currentPalette.specularHairlineGradient
    }

    public nonisolated static func isFlatFallbackRequired(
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

/// Full-bleed themed atmosphere background, automatically flattening under `.serious`/`.critical`
/// thermal states, Reduce Transparency, or Pure Stealth OLED (`usesBlur == false`).
@MainActor
public struct SapphireAtmosphereBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    public let thermalState: ProcessInfo.ThermalState

    public init(thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) {
        self.thermalState = thermalState
    }

    public var body: some View {
        let palette = KairOSThemeManager.shared.currentPalette
        let flat = ArcticGlassTheme.isFlatFallbackRequired(
            thermalState: thermalState,
            reduceTransparency: reduceTransparency
        ) || !palette.usesBlur

        ZStack {
            if flat {
                palette.flatThermalCanvas.color
            } else {
                palette.canvasGradient
                RadialGradient(
                    colors: [palette.canvasAmbientGlow.color, .clear],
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
@MainActor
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

/// Frosted themed glass card container with 1 px specular hairline border, thermal fallback,
/// and Pure Stealth OLED zero-blur enforcement.
@MainActor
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
        let palette = KairOSThemeManager.shared.currentPalette
        let flat = ArcticGlassTheme.isFlatFallbackRequired(
            thermalState: thermalState,
            reduceTransparency: reduceTransparency
        ) || !palette.usesBlur
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        content()
            .padding(14)
            .background {
                if flat {
                    shape.fill(palette.usesBlur ? palette.flatThermalSurface.color : palette.glassSurface.color)
                } else {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(shape.fill(palette.glassSurface.color))
                }
            }
            .overlay {
                if let accentBorder {
                    shape.stroke(accentBorder.opacity(0.75), lineWidth: 1.0)
                } else {
                    shape.stroke(palette.specularHairlineGradient, lineWidth: 1.0)
                }
            }
    }
}
