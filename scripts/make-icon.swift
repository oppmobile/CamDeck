import AppKit

// Draws CamDeck's app icon into an .iconset folder: swift scripts/make-icon.swift build/AppIcon.iconset

let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func render(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let size = CGFloat(pixels)

    // macOS icon grid: the shape fills ~80% of the canvas.
    let inset = size * 0.1
    let tile = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(colors: [NSColor(red: 0.10, green: 0.14, blue: 0.32, alpha: 1), NSColor(red: 0.05, green: 0.45, blue: 0.62, alpha: 1)])!
        .draw(in: shape, angle: 90)

    // Lens: concentric rings with a highlight.
    let center = NSPoint(x: tile.midX, y: tile.midY)
    func circle(_ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
    NSColor(white: 1, alpha: 0.95).setFill()
    circle(tile.width * 0.30).fill()
    NSColor(red: 0.07, green: 0.10, blue: 0.22, alpha: 1).setFill()
    circle(tile.width * 0.24).fill()
    NSGradient(colors: [NSColor(red: 0.20, green: 0.75, blue: 0.95, alpha: 1), NSColor(red: 0.35, green: 0.30, blue: 0.95, alpha: 1)])!
        .draw(in: circle(tile.width * 0.15), angle: -45)
    NSColor(white: 1, alpha: 0.85).setFill()
    let glint = tile.width * 0.045
    NSBezierPath(ovalIn: NSRect(x: center.x - tile.width * 0.075, y: center.y + tile.width * 0.03, width: glint, height: glint)).fill()

    // Zoom ticks around the lens.
    NSColor(white: 1, alpha: 0.55).setStroke()
    for index in 0..<12 {
        let angle = CGFloat(index) / 12 * 2 * .pi
        let path = NSBezierPath()
        path.lineWidth = max(1, tile.width * 0.012)
        path.move(to: NSPoint(x: center.x + cos(angle) * tile.width * 0.34, y: center.y + sin(angle) * tile.width * 0.34))
        path.line(to: NSPoint(x: center.x + cos(angle) * tile.width * (index % 3 == 0 ? 0.42 : 0.39),
                              y: center.y + sin(angle) * tile.width * (index % 3 == 0 ? 0.42 : 0.39)))
        path.stroke()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try render(points * scale).write(to: output.appendingPathComponent(name))
    }
}
print("Wrote \(output.path)")
