import AppKit

let folder = URL(fileURLWithPath: "build/App.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = size * scale
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.cgContext.scaleBy(
      x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let base = NSBezierPath(
      roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 188, yRadius: 188)
    NSGradient(
      starting: NSColor(srgbRed: 0.04, green: 0.08, blue: 0.19, alpha: 1),
      ending: NSColor(srgbRed: 0.12, green: 0.24, blue: 0.46, alpha: 1))!.draw(in: base, angle: 65)
    let mint = NSColor(srgbRed: 0.36, green: 0.96, blue: 0.83, alpha: 1)
    let orbit = NSBezierPath(ovalIn: NSRect(x: 184, y: 337, width: 656, height: 350))
    var turn = AffineTransform()
    turn.translate(x: 512, y: 512)
    turn.rotate(byDegrees: 35)
    turn.translate(x: -512, y: -512)
    orbit.transform(using: turn)
    orbit.lineWidth = 36
    mint.setStroke()
    orbit.stroke()
    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: 383, y: 383, width: 258, height: 258)).fill()
    mint.setFill()
    for (x, y) in [(781, 700), (243, 324)] {
      NSBezierPath(ovalIn: NSRect(x: CGFloat(x - 65), y: CGFloat(y - 65), width: 130, height: 130)).fill()
    }
    let name = "icon_\(size)x\(size)" + (scale == 1 ? "" : "@2x") + ".png"
    try rep.representation(using: .png, properties: [:])!.write(
      to: folder.appendingPathComponent(name))
  }
}
