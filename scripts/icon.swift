import AppKit

// The three strokes of the studio mark, drawn at each standard icon size.
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let n = size * scale
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
    ctx.scaleBy(x: CGFloat(n) / 64, y: CGFloat(n) / 64)
    ctx.setFillColor(red: 0.09, green: 0.094, blue: 0.10, alpha: 1)
    ctx.addPath(
      CGPath(
        roundedRect: CGRect(x: 4, y: 4, width: 56, height: 56),
        cornerWidth: 13, cornerHeight: 13, transform: nil))
    ctx.fillPath()
    ctx.setFillColor(red: 1, green: 0.34, blue: 0.11, alpha: 1)
    for (i, dx) in [7, -7, 7].enumerated() {
      let x = dx > 0 ? 13 : 20
      let y = 39 - i * 11
      ctx.addLines(between: [
        CGPoint(x: x, y: y), CGPoint(x: x + 31, y: y),
        CGPoint(x: x + 31 + dx, y: y + 9), CGPoint(x: x + dx, y: y + 9),
      ])
      ctx.closePath()
      ctx.fillPath()
    }
    let file = "icon_\(size)x\(size)" + (scale == 1 ? "" : "@2x") + ".png"
    try bitmap.representation(using: .png, properties: [:])!.write(
      to: directory.appendingPathComponent(file))
  }
}
