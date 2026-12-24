#!/usr/bin/env swift
import AppKit
import CoreGraphics

let rootDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let resourcesDir = rootDir.appendingPathComponent("Resources", isDirectory: true)
let iconsetDir = resourcesDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try? FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // macOS standard icon inset (~10% padding so dock optical weight matches Apple TV/Finder)
    let inset = s * 0.095
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft outer drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.02), blur: s * 0.045, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.12, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip inside squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Deep obsidian-to-midnight-indigo theater gradient
    let cs = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.12, green: 0.15, blue: 0.24, alpha: 1.0),
        CGColor(red: 0.06, green: 0.07, blue: 0.11, alpha: 1.0),
        CGColor(red: 0.03, green: 0.035, blue: 0.06, alpha: 1.0)
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: rect.midX, y: rect.maxY),
            end: CGPoint(x: rect.midX, y: rect.minY),
            options: []
        )
    }

    // Subtle top-left cyan/violet cinema projector glow
    let glowColors = [
        CGColor(red: 0.22, green: 0.72, blue: 0.98, alpha: 0.34),
        CGColor(red: 0.38, green: 0.42, blue: 0.96, alpha: 0.14),
        CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 0.5, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: rect.midX - rect.width * 0.06, y: rect.midY + rect.height * 0.14),
            startRadius: 0,
            endCenter: CGPoint(x: rect.midX, y: rect.midY),
            endRadius: rect.width * 0.62,
            options: []
        )
    }

    // Minimalist subtle cinema lens ring
    let ringRadius = rect.width * 0.315
    let ringRect = CGRect(
        x: rect.midX - ringRadius,
        y: rect.midY - ringRadius,
        width: ringRadius * 2,
        height: ringRadius * 2
    )
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.13))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokeEllipse(in: ringRect)

    // Luminous rounded Play Prism centered optically (slightly shifted right)
    let playSize = rect.width * 0.34
    let cx = rect.midX + playSize * 0.06
    let cy = rect.midY
    let p1 = CGPoint(x: cx - playSize * 0.42, y: cy + playSize * 0.48)
    let p2 = CGPoint(x: cx - playSize * 0.42, y: cy - playSize * 0.48)
    let p3 = CGPoint(x: cx + playSize * 0.52, y: cy)

    let playPath = CGMutablePath()
    let cornerR = playSize * 0.12
    playPath.move(to: CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2))
    playPath.addArc(tangent1End: p1, tangent2End: p3, radius: cornerR)
    playPath.addArc(tangent1End: p3, tangent2End: p2, radius: cornerR)
    playPath.addArc(tangent1End: p2, tangent2End: p1, radius: cornerR)
    playPath.closeSubpath()

    // Soft glow behind play prism
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.055, color: CGColor(red: 0.38, green: 0.80, blue: 1.0, alpha: 0.55))
    ctx.addPath(playPath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    ctx.fillPath()
    ctx.restoreGState()

    // Crisp luminous gradient fill on play prism
    ctx.saveGState()
    ctx.addPath(playPath)
    ctx.clip()
    let playColors = [
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.84, green: 0.94, blue: 1.0, alpha: 1.0)
    ] as CFArray
    if let playGrad = CGGradient(colorsSpace: cs, colors: playColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            playGrad,
            start: CGPoint(x: cx, y: cy + playSize * 0.5),
            end: CGPoint(x: cx, y: cy - playSize * 0.5),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.restoreGState() // End squircle clip

    // Crisp glass rim highlight around squircle
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
    if let data = renderIcon(size: px) {
        try data.write(to: iconsetDir.appendingPathComponent(name))
    }
}

print("Generated AppIcon.iconset at \(iconsetDir.path)")
