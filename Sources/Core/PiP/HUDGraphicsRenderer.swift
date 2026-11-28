import CoreGraphics
import CoreVideo
import Foundation
import UIKit

/// Pure CoreGraphics `480 x 270` (strict 16:9) Arctic Glass & Sapphire PiP HUD frame drawer.
/// Draws directly into IOSurface-backed `CVPixelBuffer` memory with zero SwiftUI/UIKit layout overhead.
@MainActor
public enum HUDGraphicsRenderer {
    public nonisolated static let width = 480
    public nonisolated static let height = 270

    public static func render(
        model: HUDRenderModel,
        palette: KairOSPalette = .liquidObsidian,
        into pixelBuffer: CVPixelBuffer
    ) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return
        }

        // Flip to top-left UIKit coordinates for crisp NSAttributedString drawing
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        // 1. Active-Theme Gradient Background (or solid black for Pure Stealth OLED)
        if palette.usesBlur {
            let bgColors = [
                palette.canvasTop.cgColor,
                palette.canvasMid.cgColor,
                palette.canvasBottom.cgColor,
            ] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0, 0.55, 1]) {
                ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: CGFloat(height)), options: [])
            }
        } else {
            ctx.setFillColor(palette.flatThermalCanvas.cgColor)
            ctx.fill(bounds)
        }

        // 2. Semantic Accent Color & Border (Dashed Amber for Demo, Solid Bullish/Bearish for Real)
        let (stateTitle, accentColor, subtitleText, showIntrabarWarning) = describeState(model: model, palette: palette)

        let insetRect = bounds.insetBy(dx: 8, dy: 8)
        let borderPath = UIBezierPath(roundedRect: insetRect, cornerRadius: 18).cgPath
        ctx.saveGState()
        ctx.addPath(borderPath)
        ctx.setLineWidth(model.accountIsDemo ? 3.0 : 2.5)
        if model.accountIsDemo {
            ctx.setLineDash(phase: 0, lengths: [10, 6])
            ctx.setStrokeColor(palette.warning.uiColor.withAlphaComponent(0.95).cgColor)
        } else {
            ctx.setStrokeColor(accentColor.withAlphaComponent(0.85).cgColor)
        }
        ctx.strokePath()
        ctx.restoreGState()

        // 3. Top Header Row: KAIROS + Connection Dot + Account Pill
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        drawText(
            "KAIROS",
            at: CGPoint(x: 24, y: 20),
            font: .systemFont(ofSize: 18, weight: .bold),
            color: palette.accent.uiColor
        )

        // Live / Stale connection dot
        let dotColor: UIColor = model.connectionIsLive
            ? palette.bullish.uiColor
            : palette.bearish.uiColor
        ctx.setFillColor(dotColor.cgColor)
        ctx.fillEllipse(in: CGRect(x: 112, y: 26, width: 10, height: 10))

        let modeTag = model.accountIsDemo ? "DEMO" : "REAL"
        drawText(
            modeTag,
            at: CGPoint(x: 130, y: 22),
            font: .monospacedSystemFont(ofSize: 14, weight: .bold),
            color: model.accountIsDemo ? palette.warning.uiColor : palette.bullish.uiColor
        )

        drawText(
            model.scanningSummaryLabel,
            at: CGPoint(x: 24, y: 50),
            font: .systemFont(ofSize: 16, weight: .semibold),
            color: palette.textPrimary.uiColor.withAlphaComponent(0.95)
        )

        // 4. Center Hero State Pill
        let pillRect = CGRect(x: 24, y: 88, width: 432, height: 92)
        let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: 16)
        accentColor.withAlphaComponent(0.20).setFill()
        pillPath.fill()
        accentColor.withAlphaComponent(0.85).setStroke()
        pillPath.lineWidth = 2.0
        pillPath.stroke()

        drawText(
            stateTitle,
            at: CGPoint(x: 40, y: 102),
            font: .systemFont(ofSize: 34, weight: .heavy),
            color: accentColor
        )

        if let countdown = model.countdownSeconds {
            let countStr = String(format: "%02ds", max(0, countdown))
            drawText(
                countStr,
                at: CGPoint(x: 356, y: 102),
                font: .monospacedDigitSystemFont(ofSize: 34, weight: .heavy),
                color: palette.textPrimary.uiColor
            )
        }

        drawText(
            subtitleText,
            at: CGPoint(x: 40, y: 148),
            font: .monospacedSystemFont(ofSize: 14, weight: .semibold),
            color: palette.textPrimary.uiColor.withAlphaComponent(0.92)
        )

        // 5. Bottom Status Strip: Intrabar Repaint Warning / Expiry Drift / Health
        var footer = "Passive Sniffer • Non-Auto-Trading"
        var footerColor = palette.textSecondary.uiColor

        if showIntrabarWarning {
            footer = "⚠ Intrabar - can repaint"
            footerColor = palette.warning.uiColor
        } else if model.expiryMismatchWarning {
            footer = "⚠ UI Expiry Mismatch (>5s drift)"
            footerColor = palette.warning.uiColor
        } else if case .signalsDisabled(let reason) = model.healthState {
            footer = "SIGNALS BLOCKED: \(reason)"
            footerColor = palette.bearish.uiColor
        } else if case .riskGuardBlind = model.healthState {
            footer = "ORDER TELEMETRY DEGRADED • HALF SIZE"
            footerColor = palette.bearish.uiColor
        }

        drawText(
            footer,
            at: CGPoint(x: 24, y: 204),
            font: .systemFont(ofSize: 14, weight: .bold),
            color: footerColor
        )

        drawText(
            "Active: \(model.activeSymbol.isEmpty ? "—" : model.activeSymbol) • \(model.activeTickSource.rawValue)",
            at: CGPoint(x: 24, y: 230),
            font: .monospacedSystemFont(ofSize: 12, weight: .medium),
            color: palette.textSecondary.uiColor.withAlphaComponent(0.9)
        )
    }

    private static func describeState(
        model: HUDRenderModel,
        palette: KairOSPalette
    ) -> (title: String, accent: UIColor, subtitle: String, intrabar: Bool) {
        let bullish = palette.bullish.uiColor
        let accent = palette.accent.uiColor
        let bearish = palette.bearish.uiColor
        let warning = palette.warning.uiColor

        switch model.armingState {
        case .lockedSignal(let sig):
            let dir = sig.direction == .call ? "CALL ▲" : "PUT ▼"
            let col: UIColor = sig.safeMargin.isTerminal
                ? warning
                : (sig.direction == .call ? bullish : bearish)
            let payout = Int((sig.payoutDecimal * 100.0).rounded())
            let sub = "\(sig.displayName) • \(sig.expiryHorizon.displayLabel) • \(sig.tier.displayLabel) \(sig.confluencePct)% • \(payout)%"
            return (dir, col, sub, sig.entryMode == .currentCandle)
        case .confirmed(let signal, _):
            let dir = signal.direction == .call ? "CALL ▲" : "PUT ▼"
            let col = signal.direction == .call ? bullish : bearish
            let payout = Int((signal.payoutDecimal * 100.0).rounded())
            let ev = String(format: "%+.1f%%", signal.expectedValue * 100.0)
            return (
                dir,
                col,
                "\(signal.displayName) • \(signal.bucket.expiryHorizon.displayLabel) • \(payout)% • EV \(ev)",
                signal.requiresIntrabarWarning
            )
        case .arming(let candidate, _):
            let dir = candidate.direction == .call ? "ARM CALL" : "ARM PUT"
            return (
                dir,
                warning,
                "\(candidate.displayName) • \(candidate.bucket.expiryHorizon.displayLabel) • Q:\(Int(candidate.setupQualityScore))",
                candidate.requiresIntrabarWarning
            )
        case .loadingHistory(let loaded, let target):
            return ("LOADING", accent, "Chart history \(loaded)/\(target) bars", false)
        case .autoScrolling(let attempt):
            return ("SCROLLING", accent, "Auto-loading chart history (burst \(attempt))", false)
        case .manualScrollRequired(let loaded, let target):
            return ("SCROLL", warning, "Drag chart left (\(loaded)/\(target) bars)", false)
        case .scanningPhase(let phase):
            return ("SCANNING", accent, phase.displayLabel, false)
        case .noSignalFound(let reason):
            return ("NO SIGNAL", accent, String(reason.displayLabel.prefix(46)), false)
        case .blocked(let reason):
            return ("BLOCKED", bearish, String(reason.displayLabel.prefix(46)), false)
        case .disciplineTelemetryOnly(let reason):
            return ("DISCIPLINE", accent, String(reason.prefix(46)), false)
        case .aborted(let symbol, let reason):
            return ("SKIPPED", warning, "\(symbol): \(reason)", false)
        case .idle:
            return ("READY", accent, "Open any chart or tap Scan", false)
        case .scanning:
            return ("SCANNING", accent, "Waiting for calibrated regime setup", false)
        }
    }

    private static func drawText(_ text: String, at point: CGPoint, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        (text as NSString).draw(at: point, withAttributes: attrs)
    }
}
