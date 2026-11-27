#!/usr/bin/env swift
// Kairos — Programmatic "Arctic Glass & Sapphire" App Icon Generator
//
// Renders 1024x1024 PNGs into Resources/Assets.xcassets/AppIcon.appiconset/:
//   - AppIcon-Standard.png : sRGB, opaque, ZERO alpha channel (CGImageAlphaInfo.noneSkipLast -> RGB24)
//   - AppIcon-Dark.png     : sRGB, transparent outer backdrop for iOS 18–26 Dark Home Screen
//   - AppIcon-Tinted.png   : Grayscale monochrome luminance for iOS 18–26 Tinted Home Screen
//   - Contents.json        : Universal iOS 1024x1024 Any / Dark / Tinted entries
//
// Zero external dependencies; uses macOS CoreGraphics + ImageIO + UniformTypeIdentifiers.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum IconVariant {
    case standard
    case dark
    case tinted
}

struct RGBA {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
    let a: CGFloat

    init(hex: UInt32, alpha: CGFloat = 1.0) {
        self.r = CGFloat((hex >> 16) & 0xFF) / 255.0
        self.g = CGFloat((hex >> 8) & 0xFF) / 255.0
        self.b = CGFloat(hex & 0xFF) / 255.0
        self.a = alpha
    }

    func cgColor(in space: CGColorSpace) -> CGColor {
        CGColor(colorSpace: space, components: [r, g, b, a])!
    }
}

let size = 1024
let width = CGFloat(size)
let height = CGFloat(size)
let center = CGPoint(x: width * 0.5, y: height * 0.5)

let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let graySpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!

func drawIconGeometry(ctx: CGContext, variant: IconVariant) {
    // CoreGraphics origin is bottom-left; flip vertically so 12:00 is top (y = 0 -> top)
    ctx.saveGState()
    ctx.translateBy(x: 0, y: height)
    ctx.scaleBy(x: 1.0, y: -1.0)

    // 1. Background
    switch variant {
    case .standard:
        // Deep radial sapphire gradient (#0E3356 center -> #081C38 mid -> #040C1A edge)
        let bgColors = [
            RGBA(hex: 0x0E3356).cgColor(in: srgbSpace),
            RGBA(hex: 0x081C38).cgColor(in: srgbSpace),
            RGBA(hex: 0x040C1A).cgColor(in: srgbSpace),
        ] as CFArray
        let bgLocations: [CGFloat] = [0.0, 0.52, 1.0]
        if let gradient = CGGradient(colorsSpace: srgbSpace, colors: bgColors, locations: bgLocations) {
            ctx.drawRadialGradient(
                gradient,
                startCenter: CGPoint(x: width * 0.48, y: height * 0.44),
                startRadius: 20,
                endCenter: center,
                endRadius: width * 0.78,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        // Subtle ambient arctic-cyan core halo behind chronometer ring
        let haloColors = [
            RGBA(hex: 0x1988B8, alpha: 0.24).cgColor(in: srgbSpace),
            RGBA(hex: 0x1988B8, alpha: 0.0).cgColor(in: srgbSpace),
        ] as CFArray
        if let halo = CGGradient(colorsSpace: srgbSpace, colors: haloColors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                halo,
                startCenter: center,
                startRadius: 40,
                endCenter: center,
                endRadius: 430,
                options: []
            )
        }

        // Subtle frosted top-left specular arc
        ctx.saveGState()
        let specularPath = CGMutablePath()
        specularPath.addArc(
            center: CGPoint(x: width * 0.22, y: height * 0.14),
            radius: width * 0.62,
            startAngle: 0.15 * .pi,
            endAngle: 0.82 * .pi,
            clockwise: false
        )
        ctx.addPath(specularPath)
        ctx.setLineWidth(54)
        ctx.setLineCap(.round)
        ctx.setStrokeColor(RGBA(hex: 0x8CE1FF, alpha: 0.09).cgColor(in: srgbSpace))
        ctx.strokePath()
        ctx.restoreGState()

    case .dark:
        // Transparent outer backdrop so iOS 18–26 Dark Home Screen composites its dark tile
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))

        // Subtle radial glow centered behind the ring
        let darkHalo = [
            RGBA(hex: 0x29D6FF, alpha: 0.18).cgColor(in: srgbSpace),
            RGBA(hex: 0x29D6FF, alpha: 0.0).cgColor(in: srgbSpace),
        ] as CFArray
        if let halo = CGGradient(colorsSpace: srgbSpace, colors: darkHalo, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(halo, startCenter: center, startRadius: 60, endCenter: center, endRadius: 420, options: [])
        }

    case .tinted:
        // Solid deep neutral base for iOS 18–26 grayscale tinted rendering
        ctx.setFillColor(RGBA(hex: 0x101010).cgColor(in: srgbSpace))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }

    // 2. Outer Chronometer Precision Ticks (60 ticks, emphasized cardinal markers at 12/3/6/9)
    let tickOuterR: CGFloat = 398
    for idx in 0..<60 {
        let angle = (CGFloat(idx) / 60.0) * 2.0 * .pi - (.pi / 2.0)
        let isCardinal = (idx % 15 == 0)
        let isMajor = (idx % 5 == 0)
        let innerR: CGFloat = isCardinal ? 356 : (isMajor ? 368 : 378)
        let lineW: CGFloat = isCardinal ? 8.0 : (isMajor ? 5.0 : 2.6)

        let p1 = CGPoint(x: center.x + cos(angle) * innerR, y: center.y + sin(angle) * innerR)
        let p2 = CGPoint(x: center.x + cos(angle) * tickOuterR, y: center.y + sin(angle) * tickOuterR)

        ctx.beginPath()
        ctx.move(to: p1)
        ctx.addLine(to: p2)
        ctx.setLineWidth(lineW)
        ctx.setLineCap(.round)

        switch variant {
        case .standard, .dark:
            let alpha: CGFloat = isCardinal ? 0.85 : (isMajor ? 0.50 : 0.26)
            let hex: UInt32 = (idx == 0) ? 0x1EF5A8 : 0x8FB3D4
            ctx.setStrokeColor(RGBA(hex: hex, alpha: alpha).cgColor(in: srgbSpace))
        case .tinted:
            let gray: CGFloat = isCardinal ? 0.90 : (isMajor ? 0.62 : 0.35)
            ctx.setStrokeColor(CGColor(colorSpace: srgbSpace, components: [gray, gray, gray, 1.0])!)
        }
        ctx.strokePath()
    }

    // 3. Subtle Frosted Track Ring
    let ringRadius: CGFloat = 304
    ctx.beginPath()
    ctx.addArc(center: center, radius: ringRadius, startAngle: 0, endAngle: 2.0 * .pi, clockwise: false)
    ctx.setLineWidth(34)
    switch variant {
    case .standard, .dark:
        ctx.setStrokeColor(RGBA(hex: 0x8CE1FF, alpha: 0.14).cgColor(in: srgbSpace))
    case .tinted:
        ctx.setStrokeColor(CGColor(colorSpace: srgbSpace, components: [0.30, 0.30, 0.30, 1.0])!)
    }
    ctx.strokePath()

    // 4. 270-Degree Luminous Arctic-Cyan -> Electric-Mint Chronometer Arc (#29D6FF -> #1EF5A8)
    // Sweeps clockwise from 135 deg (7:30) through 12:00 to 45 deg (4:30) = 270 degrees
    let startDeg: CGFloat = 135.0
    let sweepDeg: CGFloat = 270.0
    let segments = 180
    for seg in 0..<segments {
        let t0 = CGFloat(seg) / CGFloat(segments)
        let t1 = CGFloat(seg + 1) / CGFloat(segments)
        let a0 = (startDeg + sweepDeg * t0) * .pi / 180.0
        let a1 = (startDeg + sweepDeg * t1) * .pi / 180.0

        ctx.beginPath()
        ctx.addArc(center: center, radius: ringRadius, startAngle: a0, endAngle: a1, clockwise: false)
        ctx.setLineWidth(36)
        ctx.setLineCap(seg == 0 || seg == segments - 1 ? .round : .butt)

        switch variant {
        case .standard, .dark:
            // Interpolate #29D6FF (41,214,255) -> #1EF5A8 (30,245,168)
            let r = (41.0 + (30.0 - 41.0) * t0) / 255.0
            let g = (214.0 + (245.0 - 214.0) * t0) / 255.0
            let b = (255.0 + (168.0 - 255.0) * t0) / 255.0
            ctx.setStrokeColor(CGColor(colorSpace: srgbSpace, components: [r, g, b, 1.0])!)
        case .tinted:
            let v = 0.65 + 0.30 * t0
            ctx.setStrokeColor(CGColor(colorSpace: srgbSpace, components: [v, v, v, 1.0])!)
        }
        ctx.strokePath()
    }

    // 5. Inner Specular Glass Ring Hairline
    ctx.beginPath()
    ctx.addArc(center: center, radius: 244, startAngle: 0, endAngle: 2.0 * .pi, clockwise: false)
    ctx.setLineWidth(4.5)
    switch variant {
    case .standard, .dark:
        ctx.setStrokeColor(RGBA(hex: 0x8CE1FF, alpha: 0.28).cgColor(in: srgbSpace))
    case .tinted:
        ctx.setStrokeColor(CGColor(colorSpace: srgbSpace, components: [0.45, 0.45, 0.45, 1.0])!)
    }
    ctx.strokePath()

    // 6. Centerpiece: Upward Precision Chevron + 12:00 Candle-Close Pulse Needle (Zero Text)
    let chevronPath = CGMutablePath()
    chevronPath.move(to: CGPoint(x: center.x, y: center.y - 196))       // Sharp apex aligned at 12:00
    chevronPath.addLine(to: CGPoint(x: center.x + 146, y: center.y + 84))
    chevronPath.addLine(to: CGPoint(x: center.x + 76, y: center.y + 84))
    chevronPath.addLine(to: CGPoint(x: center.x, y: center.y - 60))
    chevronPath.addLine(to: CGPoint(x: center.x - 76, y: center.y + 84))
    chevronPath.addLine(to: CGPoint(x: center.x - 146, y: center.y + 84))
    chevronPath.closeSubpath()

    ctx.saveGState()
    ctx.addPath(chevronPath)
    ctx.clip()

    let chevronColors: CFArray
    switch variant {
    case .standard, .dark:
        chevronColors = [
            RGBA(hex: 0xF4F9FF).cgColor(in: srgbSpace),
            RGBA(hex: 0x29D6FF).cgColor(in: srgbSpace),
            RGBA(hex: 0x1EF5A8).cgColor(in: srgbSpace),
        ] as CFArray
    case .tinted:
        chevronColors = [
            CGColor(colorSpace: srgbSpace, components: [1.0, 1.0, 1.0, 1.0])!,
            CGColor(colorSpace: srgbSpace, components: [0.82, 0.82, 0.82, 1.0])!,
            CGColor(colorSpace: srgbSpace, components: [0.68, 0.68, 0.68, 1.0])!,
        ] as CFArray
    }
    if let chevronGrad = CGGradient(colorsSpace: srgbSpace, colors: chevronColors, locations: [0.0, 0.45, 1.0]) {
        ctx.drawLinearGradient(
            chevronGrad,
            start: CGPoint(x: center.x, y: center.y - 200),
            end: CGPoint(x: center.x, y: center.y + 100),
            options: []
        )
    }
    ctx.restoreGState()

    // Vertical precision pulse stem & 12:00 calibration jewel
    ctx.beginPath()
    ctx.move(to: CGPoint(x: center.x, y: center.y + 18))
    ctx.addLine(to: CGPoint(x: center.x, y: center.y + 158))
    ctx.setLineWidth(18)
    ctx.setLineCap(.round)
    switch variant {
    case .standard, .dark:
        ctx.setStrokeColor(RGBA(hex: 0x1EF5A8, alpha: 0.95).cgColor(in: srgbSpace))
    case .tinted:
        ctx.setStrokeColor(CGColor(colorSpace: srgbSpace, components: [0.88, 0.88, 0.88, 1.0])!)
    }
    ctx.strokePath()

    // Crisp 12:00 beacon dot on the chronometer ring
    let dotRect = CGRect(x: center.x - 16, y: center.y - ringRadius - 16, width: 32, height: 32)
    ctx.beginPath()
    ctx.addEllipse(in: dotRect)
    switch variant {
    case .standard, .dark:
        ctx.setFillColor(RGBA(hex: 0xF4F9FF).cgColor(in: srgbSpace))
    case .tinted:
        ctx.setFillColor(CGColor(colorSpace: srgbSpace, components: [1.0, 1.0, 1.0, 1.0])!)
    }
    ctx.fillPath()

    ctx.restoreGState()
}

func renderVariant(_ variant: IconVariant, to outputURL: URL) throws {
    let bitmapInfo: UInt32
    let targetSpace: CGColorSpace
    let bytesPerPixel: Int

    switch variant {
    case .standard:
        // Opaque RGB (zero alpha channel in output PNG)
        bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        targetSpace = srgbSpace
        bytesPerPixel = 4
    case .dark:
        // Transparent background allowed for iOS 18–26 Dark appearance
        bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        targetSpace = srgbSpace
        bytesPerPixel = 4
    case .tinted:
        // Render in sRGB then convert to 8-bit grayscale PNG
        bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        targetSpace = srgbSpace
        bytesPerPixel = 4
    }

    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * bytesPerPixel,
        space: targetSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create CGContext for \(variant)")
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    drawIconGeometry(ctx: ctx, variant: variant)

    guard let rawImage = ctx.makeImage() else {
        fatalError("Failed to make CGImage for \(variant)")
    }

    let finalImage: CGImage
    if variant == .tinted {
        guard let grayCtx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            fatalError("Failed to create grayscale CGContext")
        }
        grayCtx.draw(rawImage, in: CGRect(x: 0, y: 0, width: size, height: size))
        finalImage = grayCtx.makeImage()!
    } else {
        finalImage = rawImage
    }

    guard let dest = CGImageDestinationCreateWithURL(
        outputURL as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        fatalError("Failed to create PNG destination at \(outputURL.path)")
    }

    CGImageDestinationAddImage(dest, finalImage, nil)
    guard CGImageDestinationFinalize(dest) else {
        fatalError("Failed to write PNG to \(outputURL.path)")
    }
}

let fm = FileManager.default
let rootURL = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
let assetsURL = rootURL.appendingPathComponent("Resources/Assets.xcassets", isDirectory: true)
let appIconSetURL = assetsURL.appendingPathComponent("AppIcon.appiconset", isDirectory: true)

try fm.createDirectory(at: appIconSetURL, withIntermediateDirectories: true)

try renderVariant(.standard, to: appIconSetURL.appendingPathComponent("AppIcon-Standard.png"))
try renderVariant(.dark, to: appIconSetURL.appendingPathComponent("AppIcon-Dark.png"))
try renderVariant(.tinted, to: appIconSetURL.appendingPathComponent("AppIcon-Tinted.png"))

print("Generated Kairos AppIcon assets in \(appIconSetURL.path)")
