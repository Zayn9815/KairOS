import SwiftUI

/// Wraps top HUD chrome in at most ONE `GlassEffectContainer(spacing: 10)` on iOS 26+
/// when thermal state is `.nominal` or `.fair` and Reduce Transparency is disabled.
/// Automatically degrades to a plain container under `.serious`/`.critical` thermal states
/// or iOS 17–18.
@MainActor
public struct AdaptiveHudContainer<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    public let thermalState: ProcessInfo.ThermalState
    public let spacing: CGFloat
    @ViewBuilder public let content: () -> Content

    public init(
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        spacing: CGFloat = 10,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.thermalState = thermalState
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        let palette = KairOSThemeManager.shared.currentPalette
        let allowLiquidGlass = palette.usesBlur && !ArcticGlassTheme.isFlatFallbackRequired(
            thermalState: thermalState,
            reduceTransparency: reduceTransparency
        )

        #if compiler(>=6.2)
        if #available(iOS 26.0, *), allowLiquidGlass {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

/// Applies adaptive chrome to HUD surfaces with strict WCAG 2.1 AA legibility:
/// - Pure Stealth OLED (`!palette.usesBlur`): zero-blur opaque `#0A0A0A` surface at 1.0 opacity + 1px border
/// - Thermal `.serious`/`.critical` OR `accessibilityReduceTransparency`: opaque flat surface
/// - Blur themes (`palette.usesBlur`): `>= 0.88` dark scrim with accent tint capped `<= 0.14`
@MainActor
public struct AdaptiveHudChromeModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    public let thermalState: ProcessInfo.ThermalState
    public let cornerRadius: CGFloat
    public let tint: Color?
    public let dashedBorderColor: Color?

    public init(
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        cornerRadius: CGFloat = 18,
        tint: Color? = nil,
        dashedBorderColor: Color? = nil
    ) {
        self.thermalState = thermalState
        self.cornerRadius = cornerRadius
        self.tint = tint
        self.dashedBorderColor = dashedBorderColor
    }

    public func body(content: Content) -> some View {
        let palette = KairOSThemeManager.shared.currentPalette
        let flat = ArcticGlassTheme.isFlatFallbackRequired(
            thermalState: thermalState,
            reduceTransparency: reduceTransparency
        )
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        if !palette.usesBlur {
            // Pure Stealth OLED: true zero-blur opaque #0A0A0A card surface with crisp 1px border
            let oledSurface = Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 10.0 / 255.0)
            content
                .background(shape.fill(oledSurface))
                .overlay(borderOverlay(shape: shape, palette: palette))
        } else if flat {
            content
                .background(shape.fill(palette.flatThermalSurface.color))
                .overlay(borderOverlay(shape: shape, palette: palette))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                let glass: Glass = {
                    if let tint {
                        return .regular.tint(tint.opacity(0.12))
                    }
                    return .regular
                }()
                content
                    .background(shape.fill(palette.webViewScrim.color.opacity(0.90)))
                    .glassEffect(glass, in: shape)
                    .overlay(borderOverlay(shape: shape, palette: palette))
            } else {
                legacyMaterialSurface(content: content, shape: shape, palette: palette)
            }
            #else
            legacyMaterialSurface(content: content, shape: shape, palette: palette)
            #endif
        }
    }

    @ViewBuilder
    private func legacyMaterialSurface(
        content: Content,
        shape: RoundedRectangle,
        palette: KairOSPalette
    ) -> some View {
        content
            .background {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay(shape.fill(palette.webViewScrim.color.opacity(0.90)))
                    .overlay(shape.fill((tint ?? palette.accent.color).opacity(0.12)))
            }
            .overlay(borderOverlay(shape: shape, palette: palette))
    }

    @ViewBuilder
    private func borderOverlay(shape: RoundedRectangle, palette: KairOSPalette) -> some View {
        if let dashedBorderColor {
            shape.stroke(
                dashedBorderColor.opacity(0.92),
                style: StrokeStyle(lineWidth: 1.4, dash: [5, 3])
            )
        } else if !palette.usesBlur {
            shape.stroke(palette.border.color, lineWidth: 1.0)
        } else {
            shape.stroke(ArcticGlassTheme.specularHairlineGradient, lineWidth: 1.0)
        }
    }
}

public extension View {
    @MainActor
    func adaptiveHudChrome(
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        cornerRadius: CGFloat = 18,
        tint: Color? = nil,
        dashedBorderColor: Color? = nil
    ) -> some View {
        modifier(
            AdaptiveHudChromeModifier(
                thermalState: thermalState,
                cornerRadius: cornerRadius,
                tint: tint,
                dashedBorderColor: dashedBorderColor
            )
        )
    }
}
