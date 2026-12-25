// Draws Seek's app icon (a magnifier that lights up one row of a list) into an .iconset folder for iconutil.
//   swift icon.swift <out.iconset>
import AppKit
import SwiftUI

guard CommandLine.arguments.count == 2 else {
  FileHandle.standardError.write(Data("usage: swift icon.swift <out.iconset>\n".utf8))
  exit(2)
}
let out_dir = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: out_dir, withIntermediateDirectories: true)

func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
  NSColor(
    srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255,
    alpha: alpha)
}

func row(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> NSBezierPath {
  let rect = NSRect(x: x, y: y - height / 2, width: width, height: height)
  return NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2)
}

// On a 1024 canvas, as Apple's grid lays out macOS app icons: an 824 body with room for its shadow. `small`
// icons drop the list and get thicker strokes.
func draw_icon(_ context: CGContext, small: Bool) {
  let body = NSRect(x: 100, y: 100, width: 824, height: 824)
  let shape = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: body).cgPath
  let blue = NSGradient(starting: rgb(0x4C7DFF), ending: rgb(0x2A1FB8))!
  context.saveGState()
  context.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: NSColor(white: 0, alpha: 0.3).cgColor)
  context.setFillColor(rgb(0x2A1FB8).cgColor)
  context.addPath(shape)
  context.fillPath()
  context.restoreGState()
  context.saveGState()
  context.addPath(shape)
  context.clip()
  blue.draw(in: body, angle: -90)
  context.restoreGState()
  if !small {
    rgb(0xFFFFFF, alpha: 0.17).setFill()
    for (idx, width) in [380, 560, 470, 600, 330].enumerated() {
      row(x: 212, y: 780 - 134 * CGFloat(idx), width: CGFloat(width), height: 58).fill()
    }
  }

  // ring, neck and grip cast one shadow
  let center = CGPoint(x: 470, y: 554), radius: CGFloat = 212, stroke: CGFloat = small ? 84 : 62
  let along = { (distance: CGFloat) in CGPoint(x: center.x + distance * 0.7071, y: center.y - distance * 0.7071) }
  context.saveGState()
  context.setShadow(offset: CGSize(width: 0, height: -14), blur: 36, color: NSColor(white: 0, alpha: 0.35).cgColor)
  context.beginTransparencyLayer(auxiliaryInfo: nil)
  context.setStrokeColor(NSColor.white.cgColor)
  context.setLineCap(.round)
  context.addArc(center: center, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
  context.setLineWidth(stroke)
  context.strokePath()
  for (from, to, width) in [(radius, 330 as CGFloat, stroke), (316, 422, stroke + 38)] {
    context.move(to: along(from))
    context.addLine(to: along(to))
    context.setLineWidth(width)
    context.strokePath()
  }
  context.endTransparencyLayer()
  context.restoreGState()

  // the glass, over the shadow that the ring cast into it
  let inner = radius - stroke / 2 + 1
  let glass = NSRect(x: center.x - inner, y: center.y - inner, width: 2 * inner, height: 2 * inner)
  context.saveGState()
  context.addEllipse(in: glass)
  context.clip()
  blue.draw(in: body, angle: -90)
  NSGradient(starting: rgb(0xFFFFFF, alpha: 0.32), ending: rgb(0xFFFFFF, alpha: 0.1))?.draw(in: glass, angle: -60)
  if !small {
    rgb(0xFFFFFF, alpha: 0.4).setFill()
    for offset in [-146, 146] as [CGFloat] { row(x: 330, y: center.y + offset, width: 400, height: 84).fill() }
  }
  let lit = row(x: 354, y: center.y, width: small ? 232 : 420, height: small ? 118 : 100)
  NSGradient(starting: rgb(0xFFD84D), ending: rgb(0xFFA01E))?.draw(in: lit, angle: 0)
  context.restoreGState()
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
    draw_icon(context.cgContext, small: pixels <= 32)
    NSGraphicsContext.restoreGraphicsState()
    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
    guard let png = rep.representation(using: .png, properties: [:]) else {
      fatalError("icon.swift: PNG encoding failed")
    }
    try png.write(to: URL(fileURLWithPath: "\(out_dir)/\(name)"))
  }
}
