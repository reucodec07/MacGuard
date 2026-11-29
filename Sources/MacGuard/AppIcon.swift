import AppKit

/// Draws the app icon at runtime so the Dock / app-switcher / About panel show MacGuard's icon even
/// when the bundle has no .icns (the repo ships no binary assets).
enum AppIcon {
    static func make(size: CGFloat = 512) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let plate = rect.insetBy(dx: size * 0.06, dy: size * 0.06)
            let path = NSBezierPath(roundedRect: plate, xRadius: size * 0.22, yRadius: size * 0.22)
            let top    = NSColor(calibratedRed: 0.13, green: 0.68, blue: 0.66, alpha: 1)
            let bottom = NSColor(calibratedRed: 0.08, green: 0.30, blue: 0.64, alpha: 1)
            NSGradient(starting: top, ending: bottom)?.draw(in: path, angle: -90)

            if let symbol = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: nil) {
                let config = NSImage.SymbolConfiguration(pointSize: size * 0.5, weight: .semibold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
                if let glyph = symbol.withSymbolConfiguration(config) {
                    let s = glyph.size
                    let target = NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2,
                                        width: s.width, height: s.height)
                    glyph.draw(in: target)
                }
            }
            return true
        }
    }
}
