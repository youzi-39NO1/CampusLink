#!/usr/bin/env swift
import AppKit
import Foundation

// Build-time geometric artwork; no external image assets or GUI application needed.
let destination = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "dist/AppIcon.icns")
let fileManager = FileManager.default
let temporaryDirectory = fileManager.temporaryDirectory.appendingPathComponent("CampusLink-icon-\(UUID().uuidString)")
let iconset = temporaryDirectory.appendingPathComponent("AppIcon.iconset")

func renderIcon(pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw NSError(domain: "CampusLink.Icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建图标绘制上下文。"])
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    defer { NSGraphicsContext.restoreGraphicsState() }
    context.imageInterpolation = .high
    context.shouldAntialias = true
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()

    let background = NSBezierPath(roundedRect: NSRect(x: 70, y: 70, width: 884, height: 884), xRadius: 200, yRadius: 200)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.shadowBlurRadius = 24
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.19)
    shadow.set()
    NSColor(srgbRed: 0.045, green: 0.19, blue: 0.155, alpha: 1).setFill()
    background.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(
        starting: NSColor(srgbRed: 0.045, green: 0.19, blue: 0.155, alpha: 1),
        ending: NSColor(srgbRed: 0.10, green: 0.29, blue: 0.235, alpha: 1)
    )!.draw(in: background, angle: 90)

    let mint = NSColor(srgbRed: 0.73, green: 0.94, blue: 0.83, alpha: 1)
    mint.setStroke()
    mint.setFill()
    for sourceY: CGFloat in [350, 674] {
        let link = NSBezierPath()
        link.lineWidth = 62
        link.lineCapStyle = .round
        link.lineJoinStyle = .round
        link.move(to: NSPoint(x: 278, y: sourceY))
        link.line(to: NSPoint(x: 380, y: sourceY))
        link.curve(to: NSPoint(x: 662, y: 512),
                   controlPoint1: NSPoint(x: 510, y: sourceY),
                   controlPoint2: NSPoint(x: 517, y: 512))
        link.stroke()
        NSBezierPath(ovalIn: NSRect(x: 230, y: sourceY - 48, width: 96, height: 96)).fill()
    }
    NSBezierPath(ovalIn: NSRect(x: 598, y: 428, width: 168, height: 168)).fill()
    NSColor(srgbRed: 0.075, green: 0.245, blue: 0.195, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 650, y: 480, width: 64, height: 64)).fill()

    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "CampusLink.Icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法编码图标 PNG。"])
    }
    return png
}

do {
    try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: temporaryDirectory) }
    for size in [16, 32, 128, 256, 512] {
        try renderIcon(pixels: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
        try renderIcon(pixels: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
    }
    try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconset.path, "-o", destination.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, fileManager.fileExists(atPath: destination.path) else {
        throw NSError(domain: "CampusLink.Icon", code: 3, userInfo: [NSLocalizedDescriptionKey: "iconutil 未能生成有效的 ICNS。"])
    }
    print("已生成图标：\(destination.path)")
} catch {
    fputs("图标生成失败：\(error.localizedDescription)\n", stderr)
    exit(1)
}
