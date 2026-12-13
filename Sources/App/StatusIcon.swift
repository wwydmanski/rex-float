import AppKit

/// Menu bar icon: a T-rex floating in a life ring. Drawn in code as a template image (the menu bar tints it).
enum StatusIcon {
    static func image(size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let k = rect.width / 18
            let ctx = NSGraphicsContext.current!.cgContext
            ctx.scaleBy(x: k, y: k)
            draw()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Rex Float"
        return image
    }

    // Life ring seen from the side: an ellipse.
    private static let center = NSPoint(x: 9, y: 4.4)
    private static let outer = NSSize(width: 8.6, height: 4.3)
    private static let inner = NSSize(width: 4.4, height: 1.4)

    private static func point(_ t: CGFloat, _ r: NSSize) -> NSPoint {
        NSPoint(x: center.x + r.width * cos(t), y: center.y + r.height * sin(t))
    }

    /// The part of the ring between two angles (degrees, counterclockwise from the right).
    private static func band(_ from: CGFloat, _ to: CGFloat, outer o: NSSize = outer, inner i: NSSize = inner) -> NSBezierPath {
        let path = NSBezierPath()
        let steps = 24
        for n in 0...steps {
            let t = (from + (to - from) * CGFloat(n) / CGFloat(steps)) * .pi / 180
            n == 0 ? path.move(to: point(t, o)) : path.line(to: point(t, o))
        }
        for n in (0...steps).reversed() {
            path.line(to: point((from + (to - from) * CGFloat(n) / CGFloat(steps)) * .pi / 180, i))
        }
        path.close()
        return path
    }

    private static func ring(front: Bool) {
        let range: (CGFloat, CGFloat) = front ? (180, 360) : (0, 180)
        band(range.0, range.1).fill()
        // The four bands of a real life ring, as light windows in the solid ring.
        let o = NSSize(width: outer.width - 0.75, height: outer.height - 0.75)
        let i = NSSize(width: inner.width + 0.75, height: inner.height + 0.75)
        for c: CGFloat in [35, 145, 215, 325] where c > range.0 && c < range.1 {
            knockOut { band(c - 16, c + 16, outer: o, inner: i).fill() }
        }
    }

    private static func dino() -> NSBezierPath {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: 6.6, y: 3.2))         // neck, back, inside the ring
        p.line(to: NSPoint(x: 6.4, y: 10.2))
        p.curve(to: NSPoint(x: 9.4, y: 15.6), controlPoint1: NSPoint(x: 6.3, y: 13.2), controlPoint2: NSPoint(x: 7.4, y: 15.4))
        p.curve(to: NSPoint(x: 16.4, y: 14.0), controlPoint1: NSPoint(x: 12.0, y: 15.9), controlPoint2: NSPoint(x: 15.4, y: 15.3))
        p.line(to: NSPoint(x: 16.6, y: 12.6))      // snout tip
        p.line(to: NSPoint(x: 12.6, y: 12.0))      // upper jaw, mouth open
        p.line(to: NSPoint(x: 15.6, y: 10.6))      // lower jaw
        p.line(to: NSPoint(x: 15.2, y: 9.7))
        p.curve(to: NSPoint(x: 10.4, y: 9.0), controlPoint1: NSPoint(x: 13.0, y: 9.3), controlPoint2: NSPoint(x: 11.4, y: 9.4))
        p.line(to: NSPoint(x: 10.6, y: 3.2))       // neck, front
        p.close()
        return p
    }

    private static func draw() {
        NSColor.black.set()
        ring(front: false)
        // Dino, separated from the back of the ring by a thin gap.
        let body = dino()
        // Scalloped crest along the back of the head and neck, like Rex's own logo.
        let crest = NSBezierPath()
        for (x, y, r) in [(6.0, 9.0, 1.15), (6.1, 11.2, 1.2), (6.8, 13.4, 1.2), (8.5, 15.1, 1.15)] as [(CGFloat, CGFloat, CGFloat)] {
            crest.append(NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)))
        }
        knockOut { body.lineWidth = 1.4; body.stroke(); crest.lineWidth = 1.4; crest.stroke() }
        crest.fill()
        body.fill()
        knockOut { NSBezierPath(ovalIn: NSRect(x: 10.5, y: 12.9, width: 1.3, height: 1.3)).fill() }  // eye
        // Front of the ring covers the neck, again with a gap.
        let front = band(180, 360, outer: NSSize(width: outer.width + 0.6, height: outer.height + 0.6),
                         inner: NSSize(width: inner.width - 0.3, height: inner.height - 0.3))
        knockOut { front.fill() }
        ring(front: true)
    }

    /// The same drawing in color, for the app icon: white T-rex, red ring with white bands. `rect` is the glyph's box.
    static func drawColored(in rect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: rect.width / 18, y: rect.height / 18)
        draw()
        let g = NSGraphicsContext.current!
        g.saveGraphicsState()
        g.compositingOperation = .sourceAtop
        NSColor(calibratedRed: 0.90, green: 0.22, blue: 0.20, alpha: 1).set()
        NSRect(x: -2, y: -2, width: 22, height: 22).fill()
        // The T-rex white, except where the front of the ring covers it.
        var rex = [dino()]
        for (x, y, r) in [(6.0, 9.0, 1.15), (6.1, 11.2, 1.2), (6.8, 13.4, 1.2), (8.5, 15.1, 1.15)] as [(CGFloat, CGFloat, CGFloat)] {
            rex.append(NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)))
        }
        let notFront = NSBezierPath(rect: NSRect(x: -2, y: -2, width: 22, height: 22))
        notFront.append(band(180, 360, outer: NSSize(width: outer.width + 0.6, height: outer.height + 0.6),
                             inner: NSSize(width: inner.width - 0.3, height: inner.height - 0.3)))
        notFront.windingRule = .evenOdd
        g.saveGraphicsState()
        notFront.addClip()
        NSColor.white.set()
        rex.forEach { $0.fill() }
        g.restoreGraphicsState()
        // White bands of the ring in the windows.
        g.compositingOperation = .destinationOver
        let o = NSSize(width: outer.width - 0.75, height: outer.height - 0.75)
        let i = NSSize(width: inner.width + 0.75, height: inner.height + 0.75)
        NSColor(white: 0.97, alpha: 1).set()
        for c: CGFloat in [35, 145, 215, 325] { band(c - 16, c + 16, outer: o, inner: i).fill() }
        g.restoreGraphicsState()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private static func knockOut(_ body: () -> Void) {
        let ctx = NSGraphicsContext.current!
        ctx.saveGraphicsState()
        ctx.compositingOperation = .clear
        body()
        ctx.restoreGraphicsState()
    }
}
