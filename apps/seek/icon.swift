// Draws Seek's app icon (a white magnifier on a teal-to-blue squircle) into an .iconset folder for
// iconutil.
//   swift icon.swift <out.iconset>
import AppKit

guard CommandLine.arguments.count == 2 else {
  FileHandle.standardError.write(Data("usage: swift icon.swift <out.iconset>\n".utf8))
  exit(2)
}
let out_dir = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: out_dir, withIntermediateDirectories: true)

func rgb(_ hex: UInt32) -> NSColor {
  NSColor(
    srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255,
    alpha: 1)
}

// On a 1024 canvas, as Apple's grid lays out macOS app icons: an 824 body with room for its shadow.
func draw_icon(_ context: CGContext) {
  let body = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
  context.saveGState()
  context.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: NSColor(white: 0, alpha: 0.25).cgColor)
  NSColor.black.setFill()
  body.fill()
  context.restoreGState()
  NSGradient(starting: rgb(0x3EE0C4), ending: rgb(0x2F6BFF))?.draw(in: body, angle: -90)

  // ring and handle of one stroke weight, the handle starting on the ring's center line so its cap hides in it
  let center = CGPoint(x: 462, y: 562), radius: CGFloat = 178
  context.setLineWidth(72)
  context.setLineCap(.round)
  context.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
  context.move(to: CGPoint(x: center.x + radius * 0.7071, y: center.y - radius * 0.7071))
  context.addLine(to: CGPoint(x: 735, y: 289))
  context.replacePathWithStrokedPath()
  guard let glyph = context.path else { return }
  context.saveGState()  // a soft navy shadow under the glyph
  context.setShadow(
    offset: CGSize(width: 0, height: -12), blur: 40, color: rgb(0x0B2A6B).withAlphaComponent(0.3).cgColor)
  context.setFillColor(rgb(0xEAF4FF).cgColor)
  context.fillPath()
  context.restoreGState()
  context.addPath(glyph)
  context.clip()
  NSGradient(starting: rgb(0xFFFFFF), ending: rgb(0xEAF4FF))?.draw(
    in: NSRect(x: 200, y: 200, width: 624, height: 624), angle: -45)
}

for points in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = points * scale
    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep)
    else { fatalError("icon.swift: cannot make a \(pixels) px bitmap") }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    draw_icon(context.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
    guard let png = rep.representation(using: .png, properties: [:]) else {
      fatalError("icon.swift: PNG encoding failed")
    }
    try png.write(to: URL(fileURLWithPath: "\(out_dir)/\(name)"))
  }
}
