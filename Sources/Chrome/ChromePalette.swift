import AppKit

/// Colors of the panel chrome, derived from the same Rex theme as the terminal.
public struct ChromePalette {
    public var background: NSColor
    public var foreground: NSColor
    public var accent: NSColor
    public var working: NSColor
    public var blocked: NSColor
    public var done: NSColor
    public var error: NSColor

    public static let fallback = ChromePalette(
        background: NSColor(srgbRed: 0.153, green: 0.165, blue: 0.22, alpha: 1),
        foreground: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.93, alpha: 1),
        accent: NSColor(srgbRed: 0.71, green: 0.59, blue: 0.97, alpha: 1),
        working: NSColor(srgbRed: 0.96, green: 0.95, blue: 0.54, alpha: 1),
        blocked: NSColor(srgbRed: 1.0, green: 0.49, blue: 0.82, alpha: 1),
        done: NSColor(srgbRed: 0.30, green: 0.94, blue: 0.54, alpha: 1),
        error: NSColor(srgbRed: 1.0, green: 0.36, blue: 0.34, alpha: 1))

    /// Mixes foreground into background: a subtle surface for the bar and its hover states.
    /// Darker strip behind the tabs; the terminal card sits on top of it.
    /// The bar and frame: the terminal's background, darker. Half way to black reads well on a dark theme, but turns
    /// a light one muddy grey, so light backgrounds only get a shade darker.
    public var chrome: NSColor {
        let light = (background.usingColorSpace(.sRGB)?.brightnessComponent ?? 0) > 0.6
        return background.blended(withFraction: light ? 0.07 : 0.5, of: .black) ?? background
    }
    public var hairline: NSColor { foreground.withAlphaComponent(0.13) }

    public func surface(_ amount: CGFloat) -> NSColor { background.blended(withFraction: amount, of: foreground) ?? background }
}
