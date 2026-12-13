import AppKit

// Renders Resources/AppIcon.icns: the menu bar glyph in color on a "water" tile (macOS icon grid).
// Run with scripts/make-icon.sh.

func render(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)

    // Soft drop shadow, as on system icons.
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 20 * s
    shadow.shadowOffset = NSSize(width: 0, height: -8 * s)
    shadow.set()
    NSColor.black.set(); shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    // Sky over water.
    NSGradient(starting: NSColor(calibratedRed: 0.16, green: 0.20, blue: 0.30, alpha: 1),
               ending: NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.19, alpha: 1))!.draw(in: tile, angle: -90)
    let waterTop = tile.minY + tile.height * 0.36
    let water = NSBezierPath()
    water.move(to: NSPoint(x: tile.minX, y: tile.minY))
    water.line(to: NSPoint(x: tile.minX, y: waterTop))
    let waves = 4
    for n in 0..<waves {
        let w = tile.width / CGFloat(waves)
        let x0 = tile.minX + CGFloat(n) * w
        water.curve(to: NSPoint(x: x0 + w, y: waterTop),
                    controlPoint1: NSPoint(x: x0 + w * 0.3, y: waterTop + 26 * s),
                    controlPoint2: NSPoint(x: x0 + w * 0.7, y: waterTop - 26 * s))
    }
    water.line(to: NSPoint(x: tile.maxX, y: tile.minY))
    water.close()
    NSGradient(starting: NSColor(calibratedRed: 0.16, green: 0.47, blue: 0.78, alpha: 1),
               ending: NSColor(calibratedRed: 0.07, green: 0.24, blue: 0.50, alpha: 1))!.draw(in: water, angle: -90)

    // The glyph: ring centered on the waterline.
    let size = tile.width * 0.80
    let glyph = NSRect(x: tile.midX - size / 2, y: waterTop - size * (4.4 / 18), width: size, height: size)
    StatusIcon.drawColored(in: glyph)
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = CommandLine.arguments[1]
let set = out + "/AppIcon.iconset"
try? FileManager.default.removeItem(atPath: set)
try! FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! render(base * scale).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: set + "/" + name))
    }
}
try! render(1024).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out + "/AppIcon-preview.png"))
