import CoreGraphics
import Foundation
import Observation
import SwiftUI
import UIKit

/// Sendable sRGB hex + opacity token that bridges cleanly to SwiftUI `Color`, UIKit `UIColor`,
/// and CoreGraphics `CGColor` without crossing `@MainActor` boundaries.
public struct KairOSHexColor: Sendable, Equatable, Hashable {
    public let hex: UInt32
    public let opacity: Double

    public init(hex: UInt32, opacity: Double = 1.0) {
        self.hex = hex
        self.opacity = opacity
    }

    public var redComponent: Double { Double((hex >> 16) & 0xFF) / 255.0 }
    public var greenComponent: Double { Double((hex >> 8) & 0xFF) / 255.0 }
    public var blueComponent: Double { Double(hex & 0xFF) / 255.0 }

    public var color: Color {
        Color(.sRGB, red: redComponent, green: greenComponent, blue: blueComponent, opacity: opacity)
    }

    public var uiColor: UIColor {
        UIColor(
            red: CGFloat(redComponent),
            green: CGFloat(greenComponent),
            blue: CGFloat(blueComponent),
            alpha: CGFloat(opacity)
        )
    }

    public var cgColor: CGColor {
        uiColor.cgColor
    }

    public func withOpacity(_ newOpacity: Double) -> KairOSHexColor {
        KairOSHexColor(hex: hex, opacity: newOpacity)
    }
}

/// 4 WCAG 2.1 AA high-contrast dark themes engineered for live chart readability and OLED/thermal discipline.
public enum KairOSThemeID: String, CaseIterable, Identifiable, Codable, Sendable {
    case liquidObsidian = "liquid_obsidian"
    case saharaSandGlass = "sahara_sand_glass"
    case midnightQuant = "midnight_quant"
    case pureStealthOLED = "pure_stealth_oled"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .liquidObsidian: return "Liquid Obsidian"
        case .saharaSandGlass: return "Sahara Sand Glass"
        case .midnightQuant: return "Midnight Quant"
        case .pureStealthOLED: return "Pure Stealth OLED"
        }
    }

    public var subtitle: String {
        switch self {
        case .liquidObsidian: return "Obsidian glass • Electric cyan & mint"
        case .saharaSandGlass: return "Warm desert umber • Gilded sand glass"
        case .midnightQuant: return "Deep navy quant • Institutional cobalt"
        case .pureStealthOLED: return "True #000000 OLED • Zero blur stealth"
        }
    }

    public var palette: KairOSPalette {
        switch self {
        case .liquidObsidian:
            return KairOSPalette(
                id: .liquidObsidian,
                canvasTop: KairOSHexColor(hex: 0x0B0E14),
                canvasMid: KairOSHexColor(hex: 0x0F1520),
                canvasBottom: KairOSHexColor(hex: 0x131B2A),
                canvasAmbientGlow: KairOSHexColor(hex: 0x38BDF8, opacity: 0.14),
                flatThermalCanvas: KairOSHexColor(hex: 0x0B0E14),
                flatThermalSurface: KairOSHexColor(hex: 0x121722),
                glassSurface: KairOSHexColor(hex: 0x121722, opacity: 0.78),
                webViewScrim: KairOSHexColor(hex: 0x0B0E14, opacity: 0.80),
                border: KairOSHexColor(hex: 0xFFFFFF, opacity: 0.14),
                textPrimary: KairOSHexColor(hex: 0xF4F7FB),
                textSecondary: KairOSHexColor(hex: 0x94A3B8),
                onAccentText: KairOSHexColor(hex: 0x050F20),
                accent: KairOSHexColor(hex: 0x38BDF8),
                accentBright: KairOSHexColor(hex: 0x38BDF8),
                violet: KairOSHexColor(hex: 0x9D91FF),
                bullish: KairOSHexColor(hex: 0x10F5A0),
                bearish: KairOSHexColor(hex: 0xFF4D6D),
                warning: KairOSHexColor(hex: 0xFBBF24),
                neutral: KairOSHexColor(hex: 0x95A4BF),
                usesBlur: true
            )

        case .saharaSandGlass:
            return KairOSPalette(
                id: .saharaSandGlass,
                canvasTop: KairOSHexColor(hex: 0x1E1812),
                canvasMid: KairOSHexColor(hex: 0x261E16),
                canvasBottom: KairOSHexColor(hex: 0x2D2319),
                canvasAmbientGlow: KairOSHexColor(hex: 0xE8B86D, opacity: 0.15),
                flatThermalCanvas: KairOSHexColor(hex: 0x1E1812),
                flatThermalSurface: KairOSHexColor(hex: 0x3A2D20),
                glassSurface: KairOSHexColor(hex: 0x3A2D20, opacity: 0.74),
                webViewScrim: KairOSHexColor(hex: 0x1E1812, opacity: 0.78),
                border: KairOSHexColor(hex: 0xF3D5A5, opacity: 0.28),
                textPrimary: KairOSHexColor(hex: 0xFDF6EC),
                textSecondary: KairOSHexColor(hex: 0xD4BEA3),
                onAccentText: KairOSHexColor(hex: 0x050F20),
                accent: KairOSHexColor(hex: 0xE8B86D),
                accentBright: KairOSHexColor(hex: 0xF3D5A5),
                violet: KairOSHexColor(hex: 0xC4A5FF),
                bullish: KairOSHexColor(hex: 0x16D98C),
                bearish: KairOSHexColor(hex: 0xFF7A7A),
                warning: KairOSHexColor(hex: 0xF5A623),
                neutral: KairOSHexColor(hex: 0xB8ADA0),
                usesBlur: true
            )

        case .midnightQuant:
            return KairOSPalette(
                id: .midnightQuant,
                canvasTop: KairOSHexColor(hex: 0x0C1524),
                canvasMid: KairOSHexColor(hex: 0x101C30),
                canvasBottom: KairOSHexColor(hex: 0x132238),
                canvasAmbientGlow: KairOSHexColor(hex: 0x60A5FA, opacity: 0.15),
                flatThermalCanvas: KairOSHexColor(hex: 0x0C1524),
                flatThermalSurface: KairOSHexColor(hex: 0x132238),
                glassSurface: KairOSHexColor(hex: 0x132238, opacity: 0.82),
                webViewScrim: KairOSHexColor(hex: 0x0C1524, opacity: 0.82),
                border: KairOSHexColor(hex: 0x60A5FA, opacity: 0.20),
                textPrimary: KairOSHexColor(hex: 0xE8F0FA),
                textSecondary: KairOSHexColor(hex: 0x8FA6C4),
                onAccentText: KairOSHexColor(hex: 0x050F20),
                accent: KairOSHexColor(hex: 0x60A5FA),
                accentBright: KairOSHexColor(hex: 0x60A5FA),
                violet: KairOSHexColor(hex: 0x9D91FF),
                bullish: KairOSHexColor(hex: 0x22D3A6),
                bearish: KairOSHexColor(hex: 0xFF6673),
                warning: KairOSHexColor(hex: 0xF59E0B),
                neutral: KairOSHexColor(hex: 0x96A9C6),
                usesBlur: true
            )

        case .pureStealthOLED:
            return KairOSPalette(
                id: .pureStealthOLED,
                canvasTop: KairOSHexColor(hex: 0x000000),
                canvasMid: KairOSHexColor(hex: 0x000000),
                canvasBottom: KairOSHexColor(hex: 0x000000),
                canvasAmbientGlow: KairOSHexColor(hex: 0x000000, opacity: 0.0),
                flatThermalCanvas: KairOSHexColor(hex: 0x000000),
                flatThermalSurface: KairOSHexColor(hex: 0x0A0A0A),
                glassSurface: KairOSHexColor(hex: 0x0A0A0A, opacity: 0.95),
                webViewScrim: KairOSHexColor(hex: 0x000000, opacity: 0.95),
                border: KairOSHexColor(hex: 0xFFFFFF, opacity: 0.12),
                textPrimary: KairOSHexColor(hex: 0xF2F2F2),
                textSecondary: KairOSHexColor(hex: 0x9A9A9A),
                onAccentText: KairOSHexColor(hex: 0x050F20),
                accent: KairOSHexColor(hex: 0xD4D4D8),
                accentBright: KairOSHexColor(hex: 0xD4D4D8),
                violet: KairOSHexColor(hex: 0xB0A4FF),
                bullish: KairOSHexColor(hex: 0x2EE59D),
                bearish: KairOSHexColor(hex: 0xFF5263),
                warning: KairOSHexColor(hex: 0xF5B82E),
                neutral: KairOSHexColor(hex: 0x8E96A4),
                usesBlur: false
            )
        }
    }
}

/// Complete `Sendable` color & surface token set for SwiftUI views and CoreGraphics PiP HUD rendering.
public struct KairOSPalette: Sendable, Equatable {
    public let id: KairOSThemeID
    public let canvasTop: KairOSHexColor
    public let canvasMid: KairOSHexColor
    public let canvasBottom: KairOSHexColor
    public let canvasAmbientGlow: KairOSHexColor
    public let flatThermalCanvas: KairOSHexColor
    public let flatThermalSurface: KairOSHexColor
    public let glassSurface: KairOSHexColor
    public let webViewScrim: KairOSHexColor
    public let border: KairOSHexColor
    public let textPrimary: KairOSHexColor
    public let textSecondary: KairOSHexColor
    public let onAccentText: KairOSHexColor
    public let accent: KairOSHexColor
    public let accentBright: KairOSHexColor
    public let violet: KairOSHexColor
    public let bullish: KairOSHexColor
    public let bearish: KairOSHexColor
    public let warning: KairOSHexColor
    public let neutral: KairOSHexColor
    public let usesBlur: Bool

    public init(
        id: KairOSThemeID,
        canvasTop: KairOSHexColor,
        canvasMid: KairOSHexColor,
        canvasBottom: KairOSHexColor,
        canvasAmbientGlow: KairOSHexColor,
        flatThermalCanvas: KairOSHexColor,
        flatThermalSurface: KairOSHexColor,
        glassSurface: KairOSHexColor,
        webViewScrim: KairOSHexColor,
        border: KairOSHexColor,
        textPrimary: KairOSHexColor,
        textSecondary: KairOSHexColor,
        onAccentText: KairOSHexColor,
        accent: KairOSHexColor,
        accentBright: KairOSHexColor,
        violet: KairOSHexColor,
        bullish: KairOSHexColor,
        bearish: KairOSHexColor,
        warning: KairOSHexColor,
        neutral: KairOSHexColor,
        usesBlur: Bool
    ) {
        self.id = id
        self.canvasTop = canvasTop
        self.canvasMid = canvasMid
        self.canvasBottom = canvasBottom
        self.canvasAmbientGlow = canvasAmbientGlow
        self.flatThermalCanvas = flatThermalCanvas
        self.flatThermalSurface = flatThermalSurface
        self.glassSurface = glassSurface
        self.webViewScrim = webViewScrim
        self.border = border
        self.textPrimary = textPrimary
        self.textSecondary = textSecondary
        self.onAccentText = onAccentText
        self.accent = accent
        self.accentBright = accentBright
        self.violet = violet
        self.bullish = bullish
        self.bearish = bearish
        self.warning = warning
        self.neutral = neutral
        self.usesBlur = usesBlur
    }

    public static var liquidObsidian: KairOSPalette { KairOSThemeID.liquidObsidian.palette }

    public var canvasGradient: LinearGradient {
        LinearGradient(
            colors: [canvasTop.color, canvasMid.color, canvasBottom.color],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public var bullishAccentGradient: LinearGradient {
        LinearGradient(
            colors: [bullish.color, accent.color],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var secondaryHairlineGradient: LinearGradient {
        LinearGradient(
            colors: [violet.color.opacity(0.85), accent.color.opacity(0.85)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var specularHairlineGradient: LinearGradient {
        LinearGradient(
            colors: [border.color, border.color.opacity(0.28)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// `@MainActor @Observable` theme coordinator backed strictly by `MarketDataStore` (`AppMetaKey.selectedThemeID`).
/// Zero `UserDefaults` usage.
@MainActor
@Observable
public final class KairOSThemeManager {
    public static let shared = KairOSThemeManager()

    public private(set) var selectedThemeID: KairOSThemeID = .liquidObsidian

    public var currentPalette: KairOSPalette {
        selectedThemeID.palette
    }

    public init(initialThemeID: KairOSThemeID = .liquidObsidian) {
        self.selectedThemeID = initialThemeID
    }

    public func loadPersistedTheme(from marketDataStore: MarketDataStore) async {
        do {
            if let raw = try await marketDataStore.getMeta(.selectedThemeID),
               let parsed = KairOSThemeID(rawValue: raw)
            {
                if self.selectedThemeID != parsed {
                    self.selectedThemeID = parsed
                }
            }
        } catch {
            CrashAndErrorLogger.shared.log(.warning, category: "Theme", "Failed loading persisted theme: \(error.localizedDescription)")
        }
    }

    public func selectTheme(_ id: KairOSThemeID, persistTo marketDataStore: MarketDataStore? = nil) {
        if self.selectedThemeID != id {
            self.selectedThemeID = id
        }
        guard let store = marketDataStore else { return }
        Task {
            do {
                try await store.setMeta(.selectedThemeID, value: id.rawValue)
            } catch {
                CrashAndErrorLogger.shared.log(.warning, category: "Theme", "Failed persisting theme \(id.rawValue): \(error.localizedDescription)")
            }
        }
    }
}
