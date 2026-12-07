import AppKit
// Draws the Mac Fan Scope icon. Usage: swiftc Tools/make-icon.swift -o <tmp>/make-icon && <tmp>/make-icon Assets
func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px), ctx = NSGraphicsContext.current!.cgContext
    let tile = NSBezierPath(roundedRect: NSRect(x: s*0.05, y: s*0.05, width: s*0.9, height: s*0.9), xRadius: s*0.2, yRadius: s*0.2)
    NSGradient(colors: [NSColor(red: 0.07, green: 0.12, blue: 0.2, alpha: 1), NSColor(red: 0.13, green: 0.32, blue: 0.42, alpha: 1)])!
        .draw(in: tile, angle: -60)
    ctx.translateBy(x: s/2, y: s/2)
    for i in 0..<5 {
        ctx.saveGState()
        ctx.rotate(by: CGFloat(i) * 2 * .pi / 5)
        let blade = NSBezierPath()
        blade.move(to: NSPoint(x: 0, y: s*0.05))
        blade.curve(to: NSPoint(x: s*0.07, y: s*0.34), controlPoint1: NSPoint(x: -s*0.1, y: s*0.2), controlPoint2: NSPoint(x: -s*0.06, y: s*0.34))
        blade.curve(to: NSPoint(x: 0, y: s*0.05), controlPoint1: NSPoint(x: s*0.2, y: s*0.3), controlPoint2: NSPoint(x: s*0.16, y: s*0.12))
        NSColor(red: 0.75, green: 0.95, blue: 1, alpha: 0.95).setFill()
        blade.fill()
        ctx.restoreGState()
    }
    NSColor(red: 0.07, green: 0.12, blue: 0.2, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: -s*0.05, y: -s*0.05, width: s*0.1, height: s*0.1)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Assets")
let set = out.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try render(px).write(to: set.appendingPathComponent("icon_\(name).png"))
}
try render(512).write(to: out.appendingPathComponent("logo.png"))
