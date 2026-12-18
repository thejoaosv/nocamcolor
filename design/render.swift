// Renders an SVG to an sRGB PNG: render in.svg out.png <width> [height]  (square if no height)
import AppKit
let a = CommandLine.arguments, px = Int(a[3])!, py = a.count > 4 ? Int(a[4])! : px
guard let img = NSImage(contentsOfFile: a[1]) else { fatalError("can't read \(a[1])") }
let ctx = CGContext(data: nil, width: px, height: py, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
img.draw(in: NSRect(x: 0, y: 0, width: px, height: py))
let png = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: a[2]))
