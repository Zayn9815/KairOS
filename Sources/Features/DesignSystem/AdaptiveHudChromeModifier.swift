import SwiftUI

/// Wraps top HUD chrome in at most ONE `GlassEffectContainer(spacing: 10)` on iOS 26+
/// when thermal state is `.nominal` or `.fair` and Reduce Transparency is disabled.
/// Automatically degrades to a plain container under `.serious`/`.critical` thermal states
/// or iOS 17–18.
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
        let allowLiquidGlass = !ArcticGlassTheme.isFlatFallbackRequired(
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

/// Applies adaptive Arctic Glass chrome to HUD surfaces:
/// - iOS 26+ (nominal/fair thermal, transparency enabled): native Liquid Glass (`.glassEffect`)
/// - iOS 17–18 (nominal/fair thermal, transparency enabled): `.ultraThinMaterial` + 1 px specular hairline
/// - Thermal `.serious`/`.critical` OR `accessibilityReduceTransparency`: opaque `#0D1F38` flat fill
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
        let flat = ArcticGlassTheme.isFlatFallbackRequired(
            thermalState: thermalState,
            reduceTransparency: reduceTransparency
        )
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        if flat {
            content
                .background(shape.fill(ArcticGlassTheme.flatThermalSurface))
                .overlay(borderOverlay(shape: shape))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                let glass: Glass = {
                    if let tint {
                        return .regular.tint(tint.opacity(0.24))
                    }
                    return .regular
                }()
                content
                    .glassEffect(glass, in: shape)
                    .overlay(borderOverlay(shape: shape))
            } else {
                legacyMaterialSurface(content: content, shape: shape)
            }
            #else
            legacyMaterialSurface(content: content, shape: shape)
            #endif
        }
    }

    @ViewBuilder
    private func legacyMaterialSurface(content: Content, shape: RoundedRectangle) -> some View {
        content
            .background {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay(shape.fill((tint ?? ArcticGlassTheme.canvasMid).opacity(0.42)))
            }
            .overlay(borderOverlay(shape: shape))
    }

    @ViewBuilder
    private func borderOverlay(shape: RoundedRectangle) -> some View {
        if let dashedBorderColor {
            shape.stroke(
                dashedBorderColor.opacity(0.90),
                style: StrokeStyle(lineWidth: 1.4, dash: [5, 3])
            )
        } else {
            shape.stroke(ArcticGlassTheme.specularHairlineGradient, lineWidth: 1.0)
        }
    }
}

public extension View {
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
