// Renders the app icon (three stacked profile cards) to a 1024px PNG.
// Usage: swift scripts/make-icon.swift out.png
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let size: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// macOS icon grid: 824px rounded square centered in 1024.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let bg = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(red: 0.13, green: 0.14, blue: 0.20, alpha: 1), NSColor(red: 0.22, green: 0.24, blue: 0.34, alpha: 1)])!
    .draw(in: bg, angle: 90)

let colors: [NSColor] = [
    NSColor(red: 0.98, green: 0.55, blue: 0.24, alpha: 1),
    NSColor(red: 0.30, green: 0.78, blue: 0.47, alpha: 1),
    NSColor(red: 0.26, green: 0.55, blue: 0.98, alpha: 1),
]
for (k, c) in colors.enumerated() {
    let off = CGFloat(k) * 92
    let card = NSRect(x: 230 + off * 0.35, y: 560 - off * 1.45, width: 470, height: 300)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 30
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    c.setFill()
    NSBezierPath(roundedRect: card, xRadius: 48, yRadius: 48).fill()
    NSGraphicsContext.restoreGraphicsState()
    // A "profile" dot and two text lines on each card.
    NSColor.white.withAlphaComponent(0.95).setFill()
    NSBezierPath(ovalIn: NSRect(x: card.minX + 44, y: card.maxY - 112, width: 66, height: 66)).fill()
    NSColor.white.withAlphaComponent(0.75).setFill()
    NSBezierPath(roundedRect: NSRect(x: card.minX + 132, y: card.maxY - 96, width: 220, height: 30), xRadius: 15, yRadius: 15).fill()
    NSColor.white.withAlphaComponent(0.45).setFill()
    NSBezierPath(roundedRect: NSRect(x: card.minX + 132, y: card.maxY - 146, width: 150, height: 24), xRadius: 12, yRadius: 12).fill()
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
