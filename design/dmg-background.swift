// Draws the DMG window's background (1x and 2x in one TIFF): dmg-background <out.tiff>
// The lamp glow from the top, the headline, the arrow between the two icons, and colors from real things along the bottom.
// Icon positions must match design/dmg.py.
import AppKit
let W: CGFloat = 540, H: CGFloat = 360

func draw() {
  func top(_ y: CGFloat) -> CGFloat { H - y }                       // lay out from the top, like Finder does
  NSColor(srgbRed: 0.965, green: 0.961, blue: 0.953, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
  // the lamp: white light falling from the top center, where the camera and sensor are
  NSGradient(colors: [.white, NSColor.white.withAlphaComponent(0)])!
    .draw(fromCenter: NSPoint(x: W / 2, y: top(-40)), radius: 0, toCenter: NSPoint(x: W / 2, y: top(-40)), radius: 300, options: [])

  let center = NSMutableParagraphStyle(); center.alignment = .center
  func text(_ s: String, _ font: NSFont, _ color: NSColor, _ y: CGFloat, kern: CGFloat = 0) {
    let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: center, .kern: kern])
    a.draw(in: NSRect(x: 20, y: top(y) - a.size().height, width: W - 40, height: a.size().height))
  }
  text("Start reading real-life colors with your Mac now", .systemFont(ofSize: 19, weight: .semibold),
       NSColor(srgbRed: 0.114, green: 0.114, blue: 0.122, alpha: 1), 34, kern: -0.3)
  text("Drag NoCam Color into Applications", .systemFont(ofSize: 13), NSColor(srgbRed: 0.525, green: 0.525, blue: 0.545, alpha: 1), 62)

  // the arrow, between the icons at (150, 178) and (390, 178)
  let arrow = NSBezierPath(); arrow.lineWidth = 3.5; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
  arrow.move(to: NSPoint(x: 238, y: top(178))); arrow.line(to: NSPoint(x: 300, y: top(178)))
  arrow.move(to: NSPoint(x: 287, y: top(165))); arrow.line(to: NSPoint(x: 301, y: top(178))); arrow.line(to: NSPoint(x: 287, y: top(191)))
  NSColor(white: 0.55, alpha: 0.7).setStroke(); arrow.stroke()

  // colors of real things: tomato, leaf, denim, mustard, skin, lavender
  let swatches: [UInt32] = [0xD9483B, 0x5E8C3A, 0x3B5B8C, 0xE0A526, 0xD9A07A, 0x8E7CC3]
  let s: CGFloat = 22, gap: CGFloat = 10, x0 = (W - CGFloat(swatches.count) * (s + gap) + gap) / 2
  for (i, c) in swatches.enumerated() {
    NSColor(srgbRed: CGFloat(c >> 16 & 255) / 255, green: CGFloat(c >> 8 & 255) / 255, blue: CGFloat(c & 255) / 255, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: x0 + CGFloat(i) * (s + gap), y: top(320) - s / 2, width: s, height: s), xRadius: 6, yRadius: 6).fill()
  }
}

let image = NSImage(size: NSSize(width: W, height: H))
for scale in [1, 2] {
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W) * scale, pixelsHigh: Int(H) * scale, bitsPerSample: 8,
                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  rep.size = NSSize(width: W, height: H)
  NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep); draw(); NSGraphicsContext.restoreGraphicsState()
  image.addRepresentation(rep.retagging(with: .sRGB)!)
}
try! image.tiffRepresentation!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
