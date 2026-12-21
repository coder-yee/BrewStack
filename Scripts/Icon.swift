import AppKit

// Draw each macOS icon size from the same vector paths so the small versions stay sharp.
func drawIcon(pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let scale = CGFloat(pixels) / 1024
    NSGraphicsContext.current!.cgContext.scaleBy(x: scale, y: scale)

    let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tile = NSBezierPath(roundedRect: rect, xRadius: 188, yRadius: 188)
    let blue = NSColor(srgbRed: 0.14, green: 0.39, blue: 0.92, alpha: 1)
    let sky = NSColor(srgbRed: 0.28, green: 0.57, blue: 1, alpha: 1)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -14 * scale)
    shadow.shadowBlurRadius = 26 * scale
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.set()
    blue.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    // Use solid diagonal bands. The dither from NSGradient adds almost 1 MB of PNG noise.
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    for step in (1...96).reversed() {
        let t = CGFloat(step) / 96
        let side = rect.width * 2 * t
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX, y: rect.maxY))
        path.line(to: NSPoint(x: rect.minX + side, y: rect.maxY))
        path.line(to: NSPoint(x: rect.minX, y: rect.maxY - side))
        path.close()
        sky.blended(withFraction: t, of: blue)!.setFill()
        path.fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    // Curved shelves with extra separation at menu and Finder list sizes.
    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: 288, y: 610, width: 448, height: 152)).fill()
    let gap: CGFloat = pixels <= 32 ? 64 : 44
    for upper in [CGFloat(686), 515] {
        let top = upper - gap
        let bottom = upper - 171
        let shelf = NSBezierPath()
        shelf.move(to: NSPoint(x: 288, y: top))
        shelf.curve(to: NSPoint(x: 736, y: top), controlPoint1: NSPoint(x: 364, y: top - 101),
                    controlPoint2: NSPoint(x: 660, y: top - 101))
        shelf.line(to: NSPoint(x: 736, y: bottom))
        shelf.curve(to: NSPoint(x: 512, y: bottom - 76), controlPoint1: NSPoint(x: 736, y: bottom - 42),
                    controlPoint2: NSPoint(x: 636, y: bottom - 76))
        shelf.curve(to: NSPoint(x: 288, y: bottom), controlPoint1: NSPoint(x: 388, y: bottom - 76),
                    controlPoint2: NSPoint(x: 288, y: bottom - 42))
        shelf.close()
        shelf.fill()
    }
    return bitmap.representation(using: .png, properties: [:])!
}

// ICNS stores PNG representations as a FourCC, a big-endian length and the payload.
func chunk(_ tag: String, _ data: Data) -> Data {
    var result = Data(tag.utf8)
    withUnsafeBytes(of: UInt32(data.count + 8).bigEndian) { result.append(contentsOf: $0) }
    result.append(data)
    return result
}

guard CommandLine.arguments.count == 2 else { fatalError("Usage: swift Scripts/Icon.swift <output.icns>") }
let output = URL(fileURLWithPath: CommandLine.arguments[1])
let sizes = [(16, "icp4", "ic11"), (32, "icp5", "ic12"), (128, "ic07", "ic13"),
             (256, "ic08", "ic14"), (512, "ic09", "ic10")]
var entries = Data()
for (points, normal, retina) in sizes {
    entries.append(chunk(normal, drawIcon(pixels: points)))
    entries.append(chunk(retina, drawIcon(pixels: points * 2)))
}
try chunk("icns", entries).write(to: output)
guard let icon = NSImage(contentsOf: output), icon.representations.contains(where: { $0.pixelsWide == 1024 })
else { fatalError("Failed to validate generated app icon") }
