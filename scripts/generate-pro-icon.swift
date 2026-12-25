#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Usage:
//   swift scripts/generate-pro-icon.swift [--base <path-to-1024px-base-png>]
//
// Generates:
//   - images/Ghostty.icon/Assets/ProBadge.png (825x825 transparent overlay)
//   - macos/Assets.xcassets/AppIconImage.imageset/macOS-AppIcon-1024px.png
//   - macos/Assets.xcassets/AppIconImage.imageset/macOS-AppIcon-512px.png
//   - macos/Assets.xcassets/AppIconImage.imageset/macOS-AppIcon-256px-128pt@2x.png

let fileManager = FileManager.default
let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()

var basePathOverride: String?
var argIndex = 1
while argIndex < CommandLine.arguments.count {
    let arg = CommandLine.arguments[argIndex]
    if arg == "--base", argIndex + 1 < CommandLine.arguments.count {
        basePathOverride = CommandLine.arguments[argIndex + 1]
        argIndex += 2
    } else if arg == "-h" || arg == "--help" {
        print("Usage: swift scripts/generate-pro-icon.swift [--base <1024px-png>]")
        exit(0)
    } else {
        fputs("error: unknown argument '\(arg)'\n", stderr)
        exit(1)
    }
}

let iconSetDir = repoRoot.appendingPathComponent("macos/Assets.xcassets/AppIconImage.imageset")
let baseURL = basePathOverride.map { URL(fileURLWithPath: $0) }
    ?? iconSetDir.appendingPathComponent("macOS-AppIcon-1024px.png")
let proBadgeAssetURL = repoRoot.appendingPathComponent("images/Ghostty.icon/Assets/ProBadge.png")

func fail(_ message: String) -> Never {
    fputs("error: \(message)\n", stderr)
    exit(1)
}

func makeRGBAContext(width: Int, height: Int) -> CGContext {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fail("Failed to create \(width)x\(height) CGContext")
    }
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    return ctx
}

func writePNG(_ image: CGImage, to url: URL) {
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: image.width, height: image.height)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fail("Failed to encode PNG for \(url.path)")
    }
    do {
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    } catch {
        fail("Failed to write \(url.path): \(error)")
    }
}

func loadCGImage(from url: URL) -> CGImage {
    guard let nsImage = NSImage(contentsOf: url),
          let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fail("Failed to load image from \(url.path)")
    }
    return cgImage
}

func rgba(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

func nsColor(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> NSColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

func roundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func drawProBadge(in ctx: CGContext) {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    // Lower-right of the inner CRT screen in 1024x1024 bottom-up coords
    let badgeRect = CGRect(x: 472, y: 214, width: 334, height: 150)
    let cornerRadius: CGFloat = 42
    let pillPath = roundedRectPath(badgeRect, radius: cornerRadius)

    // 1. Deep navy drop shadow for crisp separation from the CRT dot matrix
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10),
        blur: 24,
        color: rgba(0x020617, 0.72)
    )
    ctx.addPath(pillPath)
    ctx.setFillColor(rgba(0xF5A623, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Subtle warm gold outer ambient glow
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: 22,
        color: rgba(0xFFD24D, 0.42)
    )
    ctx.addPath(pillPath)
    ctx.setFillColor(rgba(0xF5A623, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 3. Metallic gold vertical linear gradient fill
    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.clip()

    let fillColors = [
        rgba(0xFFE680, 1.0), // top bright gold
        rgba(0xF5A623, 1.0), // rich mid gold
        rgba(0xCC7000, 1.0), // deep amber bronze bottom
    ] as CFArray
    let fillLocations: [CGFloat] = [0.0, 0.48, 1.0]
    let fillGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: fillColors,
        locations: fillLocations
    )!
    ctx.drawLinearGradient(
        fillGradient,
        start: CGPoint(x: badgeRect.midX, y: badgeRect.maxY),
        end: CGPoint(x: badgeRect.midX, y: badgeRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 4. Curved top specular gloss highlight (~46% upper region)
    let glossRect = CGRect(
        x: badgeRect.minX - 28,
        y: badgeRect.minY + badgeRect.height * 0.54,
        width: badgeRect.width + 56,
        height: badgeRect.height * 0.72
    )
    let glossPath = CGPath(ellipseIn: glossRect, transform: nil)
    ctx.saveGState()
    ctx.addPath(glossPath)
    ctx.clip()
    let glossColors = [
        rgba(0xFFFFFF, 0.42),
        rgba(0xFFF6CC, 0.14),
        rgba(0xFFFFFF, 0.0),
    ] as CFArray
    let glossGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: glossColors,
        locations: [0.0, 0.65, 1.0]
    )!
    ctx.drawLinearGradient(
        glossGradient,
        start: CGPoint(x: badgeRect.midX, y: badgeRect.maxY),
        end: CGPoint(x: badgeRect.midX, y: badgeRect.minY + badgeRect.height * 0.48),
        options: []
    )
    ctx.restoreGState()

    // Subtle dark inner bottom lip for extra tactile depth
    ctx.saveGState()
    ctx.setStrokeColor(rgba(0x6E3100, 0.35))
    ctx.setLineWidth(6)
    ctx.addPath(roundedRectPath(badgeRect.insetBy(dx: 2, dy: 2), radius: cornerRadius - 2))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState() // end pill clip

    // 5. Crisp 4px top-lit bevel border stroke
    ctx.saveGState()
    let borderStrokeWidth: CGFloat = 4.0
    let borderPath = roundedRectPath(
        badgeRect.insetBy(dx: borderStrokeWidth / 2, dy: borderStrokeWidth / 2),
        radius: cornerRadius - borderStrokeWidth / 2
    )
    ctx.addPath(borderPath)
    ctx.setLineWidth(borderStrokeWidth)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let borderColors = [
        rgba(0xFFF7D1, 0.98),
        rgba(0xFFD56B, 0.9),
        rgba(0xA65200, 0.98),
    ] as CFArray
    let borderGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: borderColors,
        locations: [0.0, 0.5, 1.0]
    )!
    ctx.drawLinearGradient(
        borderGradient,
        start: CGPoint(x: badgeRect.midX, y: badgeRect.maxY),
        end: CGPoint(x: badgeRect.midX, y: badgeRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 6. Heavy rounded "PRO" text with subtle downward light emboss
    let baseFont = NSFont.systemFont(ofSize: 94, weight: .heavy)
    let fontDescriptor = baseFont.fontDescriptor.withDesign(.rounded) ?? baseFont.fontDescriptor
    let proFont = NSFont(descriptor: fontDescriptor, size: 94) ?? baseFont

    let text = "PRO"
    let baseAttrs: [NSAttributedString.Key: Any] = [
        .font: proFont,
        .kern: 4.0,
    ]
    var embossAttrs = baseAttrs
    embossAttrs[.foregroundColor] = nsColor(0xFFF0AF, 0.55)
    var mainAttrs = baseAttrs
    mainAttrs[.foregroundColor] = nsColor(0x0A122A, 1.0)

    let embossString = NSAttributedString(string: text, attributes: embossAttrs)
    let mainString = NSAttributedString(string: text, attributes: mainAttrs)

    let textSize = mainString.size()
    // Center optically inside the badge (slightly compensating for kerning trailing space)
    let textX = badgeRect.midX - textSize.width / 2.0 + 1.0
    let textY = badgeRect.midY - textSize.height / 2.0 - 1.5

    let graphicsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphicsContext

    embossString.draw(at: NSPoint(x: textX, y: textY - 2.0))
    mainString.draw(at: NSPoint(x: textX, y: textY))

    NSGraphicsContext.restoreGraphicsState()
}

func resizeImage(_ image: CGImage, width: Int, height: Int) -> CGImage {
    let ctx = makeRGBAContext(width: width, height: height)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

// 1. Render badge on transparent 1024x1024 canvas
let badgeCanvasCtx = makeRGBAContext(width: 1024, height: 1024)
drawProBadge(in: badgeCanvasCtx)
let badge1024 = badgeCanvasCtx.makeImage()!

// 2. Center-crop 825x825 matching Screen.png alignment (offset (1024 - 825)/2 = 99.5)
let proBadge825Ctx = makeRGBAContext(width: 825, height: 825)
proBadge825Ctx.draw(badge1024, in: CGRect(x: -99.5, y: -99.5, width: 1024, height: 1024))
let proBadge825 = proBadge825Ctx.makeImage()!
writePNG(proBadge825, to: proBadgeAssetURL)
print("Wrote \(proBadgeAssetURL.path) (\(proBadge825.width)x\(proBadge825.height))")

// 3. Composite over base 1024x1024 icon
let baseImage = loadCGImage(from: baseURL)
let compositeCtx = makeRGBAContext(width: 1024, height: 1024)
compositeCtx.draw(baseImage, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
compositeCtx.draw(badge1024, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
let composite1024 = compositeCtx.makeImage()!

let out1024URL = iconSetDir.appendingPathComponent("macOS-AppIcon-1024px.png")
let out512URL = iconSetDir.appendingPathComponent("macOS-AppIcon-512px.png")
let out256URL = iconSetDir.appendingPathComponent("macOS-AppIcon-256px-128pt@2x.png")

writePNG(composite1024, to: out1024URL)
print("Wrote \(out1024URL.path) (1024x1024)")

let composite512 = resizeImage(composite1024, width: 512, height: 512)
writePNG(composite512, to: out512URL)
print("Wrote \(out512URL.path) (512x512)")

let composite256 = resizeImage(composite1024, width: 256, height: 256)
writePNG(composite256, to: out256URL)
print("Wrote \(out256URL.path) (256x256)")
