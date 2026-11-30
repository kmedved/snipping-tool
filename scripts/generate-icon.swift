#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output.icns>\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])
let tmpDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("snipping-icon-\(UUID().uuidString)")
let iconsetDir = tmpDir.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

func renderIcon(pixels: Int) -> CGImage? {
    let s = CGFloat(pixels)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: pixels,
        height: pixels,
        bitsPerComponent: 8,
        bytesPerRow: pixels * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    // Full-bleed rounded squircle background (macOS 26+ icon style).
    let bounds = CGRect(x: 0, y: 0, width: s, height: s)
    let cornerRadius = s * 0.225
    let bgPath = CGPath(roundedRect: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        CGColor(colorSpace: cs, components: [0.11, 0.45, 0.96, 1.0])!,
        CGColor(colorSpace: cs, components: [0.06, 0.24, 0.68, 1.0])!,
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: 0, y: s),
            end: CGPoint(x: s, y: 0),
            options: []
        )
    }

    // Subtle top sheen
    let sheenColors = [
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.22])!,
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.0])!,
    ] as CFArray
    if let sheen = CGGradient(colorsSpace: cs, colors: sheenColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            sheen,
            start: CGPoint(x: s * 0.5, y: s),
            end: CGPoint(x: s * 0.5, y: s * 0.42),
            options: []
        )
    }
    ctx.restoreGState()

    // Dashed capture frame inside the icon
    let frameInset = s * 0.19
    let captureRect = bounds.insetBy(dx: frameInset, dy: frameInset)
    let framePath = CGPath(roundedRect: captureRect, cornerWidth: s * 0.07, cornerHeight: s * 0.07, transform: nil)
    ctx.saveGState()
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 0.14])!)
    ctx.addPath(framePath)
    ctx.fillPath()

    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1, 1, 1, 0.92])!)
    ctx.setLineWidth(max(1.5, s * 0.036))
    ctx.setLineCap(.round)
    ctx.setLineDash(phase: 0, lengths: [s * 0.085, s * 0.065])
    ctx.addPath(framePath)
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp scissors / snip blades centered inside
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1.0])!)
    ctx.setLineWidth(max(2.0, s * 0.055))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Two scissor handles (circles on lower-left)
    let r = s * 0.085
    let h1 = CGRect(x: s * 0.28 - r, y: s * 0.31 - r, width: r * 2, height: r * 2)
    let h2 = CGRect(x: s * 0.45 - r, y: s * 0.24 - r, width: r * 2, height: r * 2)
    ctx.strokeEllipse(in: h1)
    ctx.strokeEllipse(in: h2)

    // Crossed blades
    ctx.move(to: CGPoint(x: s * 0.34, y: s * 0.37))
    ctx.addLine(to: CGPoint(x: s * 0.72, y: s * 0.69))
    ctx.move(to: CGPoint(x: s * 0.48, y: s * 0.32))
    ctx.addLine(to: CGPoint(x: s * 0.57, y: s * 0.74))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()
}

let sizes: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for entry in sizes {
    guard let img = renderIcon(pixels: entry.px) else {
        fputs("Failed to render icon size \(entry.px)\n", stderr)
        exit(1)
    }
    let rep = NSBitmapImageRep(cgImage: img)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fputs("Failed to encode icon PNG \(entry.name)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetDir.appendingPathComponent(entry.name))
}

try FileManager.default.createDirectory(
    at: outputICNS.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", outputICNS.path]
try proc.run()
proc.waitUntilExit()
if proc.terminationStatus != 0 {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}
