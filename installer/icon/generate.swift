// Render each scale directly so Finder, the disk image and setup share a
// crisp icon. No downloaded artwork or image processing dependencies.
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let folder = output.deletingPathExtension().appendingPathExtension("iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }

func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
}

func tile(_ rect: NSRect, _ radius: CGFloat, _ top: Int, _ bottom: Int, shadow: CGFloat = 0) {
    NSGraphicsContext.saveGraphicsState()
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    if shadow > 0 {
        let shade = NSShadow()
        shade.shadowBlurRadius = shadow
        shade.shadowOffset = NSSize(width: 0, height: -shadow * 0.55)
        shade.shadowColor = NSColor.black.withAlphaComponent(0.33)
        shade.set()
        color(bottom).setFill()
        path.fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(top), ending: color(bottom))!.draw(in: path, angle: -90)
    path.lineWidth = 5
    NSColor.white.withAlphaComponent(0.24).setStroke()
    path.stroke()
}

func render(_ pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let factor = CGFloat(pixels) / 1024
    NSGraphicsContext.current!.cgContext.scaleBy(x: factor, y: factor)
    tile(NSRect(x: 100, y: 100, width: 824, height: 824), 186, 0x43B9FC, 0x2530A7, shadow: 28)
    tile(NSRect(x: 209, y: 261, width: 606, height: 482), 72, 0xE7FAFF, 0x74C8FF, shadow: 28)
    tile(NSRect(x: 239, y: 300, width: 546, height: 374), 42, 0x399DE2, 0x164185)
    tile(NSRect(x: 175, y: 219, width: 674, height: 239), 75, 0x243965, 0x101E41, shadow: 35)
    for (i, pair) in [(0x55F2E0, 0x0EA8D5), (0xFFE289, 0xF37843), (0xFFA1D7, 0xB044E3)].enumerated() {
        let x = CGFloat(232 + 202 * i)
        tile(NSRect(x: x, y: 273, width: 156, height: 156), 38, pair.0, pair.1, shadow: 10)
        if pixels >= 64 {
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: x + 69, y: 235, width: 18, height: 18)).fill()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try render(size * scale).write(to: folder.appendingPathComponent(name))
    }
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", "-o", output.path, folder.path]
try tool.run()
tool.waitUntilExit()
if tool.terminationStatus != 0 { exit(tool.terminationStatus) }
