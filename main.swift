// NoCam Color: hold anything to your MacBook's screen and it reads the color. Lives in the menu bar; the camera stays off.
//
// The screen lights the object, blinks black once to measure the room, and the True Tone light sensor beside the
// camera reads what bounces back. Built on nocamera by Cody Collier (MIT, https://github.com/os6/nocamera): the sensor
// calls, color math, white reference and detection thresholds come from it, measured on real hardware.
//
// Click the menu bar icon to read. Esc closes. Space reads right away. Cmd-C copies the color shown.
import AppKit
import Metal
import QuartzCore
import ServiceManagement
import SwiftUI

typealias V3 = (Double, Double, Double)
typealias P = UnsafeMutableRawPointer

// MARK: the sensor (private IOKit HID calls; read-only, needs no permission)
let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)!
func sym<T>(_ n: String, _ t: T.Type) -> T { unsafeBitCast(dlsym(iokit, n)!, to: T.self) }
let hidCreate    = sym("IOHIDEventSystemClientCreate", (@convention(c) (P?) -> P?).self)
let setMatching  = sym("IOHIDEventSystemClientSetMatching", (@convention(c) (P?, CFDictionary?) -> Void).self)
let copyServices = sym("IOHIDEventSystemClientCopyServices", (@convention(c) (P?) -> Unmanaged<CFArray>?).self)
let copyEvent    = sym("IOHIDServiceClientCopyEvent", (@convention(c) (P?, Int64, Int32, Int64) -> P?).self)
let getFloat     = sym("IOHIDEventGetFloatValue", (@convention(c) (P?, Int32) -> Double).self)
let setProp      = sym("IOHIDServiceClientSetProperty", (@convention(c) (P?, CFString, CFTypeRef) -> Bool).self)
let ALS: Int64 = 12                                         // kIOHIDEventTypeAmbientLightSensor
@inline(__always) func field(_ i: Int32) -> Int32 { Int32(ALS << 16) | i }
let fieldX = field(7), fieldY = field(8), fieldZ = field(9) // CIE X, Y, Z
let reportIntervalKey: CFString = "ReportInterval" as CFString
let reportIntervalVal: CFNumber = 20_000 as CFNumber
let alsMatchingDict: CFDictionary = ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 0x0004] as CFDictionary
@inline(__always) func cfRelease(_ p: P) { Unmanaged<AnyObject>.fromOpaque(p).release() }

// One HID client per reading session, released on close, so the faster report rate never outlives the window.
final class Sensor {
  private let client: P, service: P
  init?() {
    guard let c = hidCreate(nil) else { return nil }
    func servicesFor(_ matching: CFDictionary?) -> [P] {
      setMatching(c, matching)
      guard let arr = copyServices(c)?.takeRetainedValue() else { return [] }
      let count = CFArrayGetCount(arr)
      var out: [P] = []; out.reserveCapacity(count)
      for i in 0..<count {
        if let ptr = CFArrayGetValueAtIndex(arr, i) { out.append(P(mutating: ptr)) }
      }
      return out
    }
    func probeALS(_ list: [P]) -> [P] {
      var out: [P] = []
      for s in list {
        if let e = copyEvent(s, ALS, 0, 0) { cfRelease(e); out.append(s) }
      }
      return out
    }

    // Fast path: ask IOKit directly for the Apple Ambient Light Sensor (0xFF00 / 0x0004) instead of scanning all ~140 HID services
    var all = servicesFor(alsMatchingDict)
    var found = probeALS(all)
    if found.isEmpty {
      if !all.isEmpty {
        for s in all { _ = setProp(s, reportIntervalKey, reportIntervalVal) }
        for _ in 0..<5 where found.isEmpty { usleep(20_000); found = probeALS(all) }
      }
      // Fallback: full unfiltered scan for Macs with a non-standard ALS usage page
      if found.isEmpty {
        all = servicesFor(nil)
        found = probeALS(all)
        if found.isEmpty {
          for s in all { _ = setProp(s, reportIntervalKey, reportIntervalVal) }
          for _ in 0..<15 where found.isEmpty { usleep(40_000); found = probeALS(all) }
        }
      }
    }
    // prefer a sensor already reporting color (skip extra IPC when only one ALS service exists)
    let chosen: P?
    if found.count == 1 {
      chosen = found[0]
    } else {
      chosen = found.first(where: { Sensor.read($0).map { $0.0 + $0.1 + $0.2 > 0 } ?? false }) ?? found.first
    }
    guard let s = chosen else {
      cfRelease(c); return nil
    }
    _ = Unmanaged<AnyObject>.fromOpaque(s).retain()
    client = c; service = s
    _ = setProp(s, reportIntervalKey, reportIntervalVal)
  }
  deinit { cfRelease(service); cfRelease(client) }
  @inline(__always)
  static func read(_ s: P) -> V3? {
    guard let e = copyEvent(s, ALS, 0, 0) else { return nil }
    let v = (getFloat(e, fieldX), getFloat(e, fieldY), getFloat(e, fieldZ))
    cfRelease(e)
    return v
  }
  @inline(__always) func read() -> V3? { Sensor.read(service) }
}

// The brightness setting (0 to 1), through the private framework the brightness keys use. The screen is the lamp, and
// how much light it gives depends on the setting (a lot on displays without XDR headroom, like the MacBook Air), so
// each scan runs at full brightness and puts the setting back. Where that can't be set, it asks for at least half.
typealias GetBrightness = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
typealias SetBrightness = @convention(c) (UInt32, Float) -> Int32
let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
let getBrightness = displayServices.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetBrightness.self) }
let setBrightness = displayServices.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: SetBrightness.self) }
@inline(__always)
func brightness(_ id: CGDirectDisplayID) -> Double? {
  guard let f = getBrightness else { return nil }
  var b: Float = 0
  return f(id, &b) == 0 ? Double(b) : nil
}
let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
func displayID(_ s: NSScreen) -> CGDirectDisplayID { (s.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value ?? 0 }
func builtInScreen() -> NSScreen? { NSScreen.screens.first { CGDisplayIsBuiltin(displayID($0)) != 0 } }
func builtInDisplayID() -> CGDirectDisplayID? {             // CoreGraphics only, so it's safe off the main thread
  var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
  guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return nil }
  return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
}
// XDR panels (mini-LED and PROLED MacBook Pros) can shine 16x SDR white or more; the others about 2x or not at all
func headroom() -> Double { Double(builtInScreen()?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) }
func isXDR() -> Bool { headroom() >= 8 }
// No notch: the sensor sits in the bezel above the lit pixels, so little light reaches it
func hasBezel() -> Bool { builtInScreen().map { $0.safeAreaInsets.top == 0 } ?? false }

// MARK: color & cached preferences
let defaults = UserDefaults.standard
// White paper under the scan light, measured on an M5 Max MacBook Pro (XDR) by nocamera. Other displays shine less
// light, so they're asked to calibrate once with white paper (Settings > Calibrate replaces it any time).
let factoryWhite: V3 = (641.7, 674.2, 712.8)

final class Prefs {
  static let shared = Prefs()
  var white: V3?
  var leakVal: V3?
  var format: Int = 0
  var autoCopy: Bool = true
  var recent: [String] = []
  var whiteAsked: Bool = false

  private init() {
    reload()
    NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { [weak self] _ in
      self?.reload()
    }
  }
  static func parseV3(_ s: String?) -> V3? {
    guard let s, !s.isEmpty else { return nil }
    let p = s.split(separator: " ")
    guard p.count == 3, let a = Double(p[0]), let b = Double(p[1]), let c = Double(p[2]) else { return nil }
    return (a, b, c)
  }
  func reload() {
    white = Prefs.parseV3(defaults.string(forKey: "white"))
    leakVal = Prefs.parseV3(defaults.string(forKey: "leak"))
    format = defaults.integer(forKey: "format")
    autoCopy = defaults.object(forKey: "autoCopy") == nil ? true : defaults.bool(forKey: "autoCopy")
    recent = defaults.stringArray(forKey: "recent") ?? []
    whiteAsked = defaults.bool(forKey: "whiteAsked")
  }
}

func stored(_ key: String) -> V3? {
  if key == "white" { return Prefs.shared.white }
  if key == "leak" { return Prefs.shared.leakVal }
  return Prefs.parseV3(defaults.string(forKey: key))
}
func store(_ v: V3, _ key: String) {
  defaults.set("\(v.0) \(v.1) \(v.2)", forKey: key)
  if key == "white" { Prefs.shared.white = v }
  else if key == "leak" { Prefs.shared.leakVal = v }
}
@inline(__always) func whiteRef() -> V3 { Prefs.shared.white ?? factoryWhite }
// The screen's own light reaching the sensor with nothing held (inside the glass, around the camera). On a MacBook Air
// at full brightness it's about 60, close to the 7% "nothing there" line, so calibrating measures it first and every
// reading has it taken out. The factory white came without one: it counts as zero.
@inline(__always) func leak() -> V3 { Prefs.shared.white == nil ? (0, 0, 0) : Prefs.shared.leakVal ?? (0, 0, 0) }
@inline(__always) func minus(_ a: V3, _ b: V3) -> V3 { (max(a.0 - b.0, 0), max(a.1 - b.1, 0), max(a.2 - b.2, 0)) }

// Fast exact-endpoint Chebyshev polynomials (Estrin parallel evaluation, max error < 6.4e-7 on [0, 1], exact at 0 & 1)
@inline(__always)
func lin(_ c: Double) -> Double {
  if c <= 0.04045 { return c * (1.0 / 12.92) }
  let x = (c + 0.055) * (1.0 / 1.055)
  if c > 1.0 { return pow(x, 2.4) }
  let u = x.squareRoot().squareRoot()
  let u2 = u * u
  let u4 = u2 * u2
  let a0 = -1.426759961530074e-02 + 2.560273807398413e-01 * u
  let a1 = 1.024366878991044e+00 - 3.868351627745553e-01 * u
  let a2 = 1.478100140855420e-01 - 2.710151142657136e-02 * u
  let p = (a0 + a1 * u2) + a2 * u4
  return (x * x) * p
}
@inline(__always)
func gam(_ v: Double) -> Double {
  if v <= 0.0031308 { return v <= 0 ? 0 : 12.92 * v }
  if v >= 1.0 { return 1.0 }
  let u = v.squareRoot().squareRoot()
  let u2 = u * u
  let u4 = u2 * u2
  let a0 = -5.851316890871110e-02 + 1.245370328409004e-01 * u
  let a1 = 1.455868853065559e+00 - 1.138208088577903e+00 * u
  let a2 = 1.177336160440030e+00 - 8.653897853074267e-01 * u
  let a3 = 3.763348390138675e-01 - 7.196584256631640e-02 * u
  return (a0 + a1 * u2) + (a2 + a3 * u2) * u4
}

// sensor XYZ, relative to the white reference, to sRGB 0...1
@inline(__always)
func rgb(_ d: V3, _ ref: V3) -> V3 {
  let rn = d.0 / ref.0, gn = d.1 / ref.1, bn = d.2 / ref.2
  let top = max(rn, max(gn, bn))
  let scale = top > 1.0 ? (1.0 / top) : 1.0
  let X = rn * (0.9505 * scale), Y = gn * scale, Z = bn * (1.089 * scale)
  return (
    gam(3.2406 * X - 1.5372 * Y - 0.4986 * Z),
    gam(-0.9689 * X + 1.8758 * Y + 0.0415 * Z),
    gam(0.0557 * X - 0.2040 * Y + 1.0570 * Z)
  )
}
@inline(__always) func byte(_ v: Double) -> Int { Int((v * 255.0).rounded()) }

@inline(__always)
private func hexDigit(_ nibble: Int) -> UInt8 {
  let n = UInt8(nibble & 0xF)
  return n < 10 ? (48 &+ n) : (55 &+ n)
}

func hexOf(_ c: V3) -> String {
  let r = byte(c.0), g = byte(c.1), b = byte(c.2)
  return String(unsafeUninitializedCapacity: 7) { buf in
    buf[0] = 0x23 // '#'
    buf[1] = hexDigit(r >> 4); buf[2] = hexDigit(r)
    buf[3] = hexDigit(g >> 4); buf[4] = hexDigit(g)
    buf[5] = hexDigit(b >> 4); buf[6] = hexDigit(b)
    return 7
  }
}

@inline(__always)
private func writeUInt(_ v: Int, into buf: UnsafeMutableBufferPointer<UInt8>, at pos: inout Int) {
  if v >= 100 {
    let d2 = v / 100
    let rem = v - d2 * 100
    let d1 = rem / 10
    buf[pos] = 48 &+ UInt8(d2); buf[pos + 1] = 48 &+ UInt8(d1); buf[pos + 2] = 48 &+ UInt8(rem - d1 * 10)
    pos += 3
  } else if v >= 10 {
    let d1 = v / 10
    buf[pos] = 48 &+ UInt8(d1); buf[pos + 1] = 48 &+ UInt8(v - d1 * 10)
    pos += 2
  } else {
    buf[pos] = 48 &+ UInt8(v)
    pos += 1
  }
}

@inline(__always) private func digitCount(_ v: Int) -> Int { v >= 100 ? 3 : (v >= 10 ? 2 : 1) }

func rgbOf(_ c: V3) -> String {
  let r = byte(c.0), g = byte(c.1), b = byte(c.2)
  let cap = 9 + digitCount(r) + digitCount(g) + digitCount(b)
  return String(unsafeUninitializedCapacity: cap) { buf in
    buf[0] = 0x72; buf[1] = 0x67; buf[2] = 0x62; buf[3] = 0x28 // "rgb("
    var i = 4
    writeUInt(r, into: buf, at: &i)
    buf[i] = 0x2C; buf[i + 1] = 0x20; i += 2 // ", "
    writeUInt(g, into: buf, at: &i)
    buf[i] = 0x2C; buf[i + 1] = 0x20; i += 2 // ", "
    writeUInt(b, into: buf, at: &i)
    buf[i] = 0x29; i += 1 // ")"
    return i
  }
}

func oklchOf(_ c: V3) -> String {
  let r = lin(c.0), g = lin(c.1), b = lin(c.2)
  let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
  let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
  let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
  let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
  let A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
  let B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
  let C = (A * A + B * B).squareRoot()
  let h: Double
  if C < 0.0005 {
    h = 0
  } else {
    var deg = atan2(B, A) * (180.0 / .pi)
    if deg < 0 { deg += 360.0 }
    h = deg >= 360.0 ? deg - 360.0 : deg
  }
  let l10 = max(0, Int((L * 1000.0).rounded(.toNearestOrEven)))
  let c1000 = max(0, Int((C * 1000.0).rounded(.toNearestOrEven)))
  let h10 = max(0, Int((h * 10.0).rounded(.toNearestOrEven)))
  return String(unsafeUninitializedCapacity: 32) { buf in
    // "oklch("
    buf[0] = 0x6F; buf[1] = 0x6B; buf[2] = 0x6C; buf[3] = 0x63; buf[4] = 0x68; buf[5] = 0x28
    var i = 6
    writeUInt(l10 / 10, into: buf, at: &i)
    buf[i] = 0x2E; buf[i + 1] = 48 &+ UInt8(l10 % 10); buf[i + 2] = 0x25; buf[i + 3] = 0x20; i += 4 // ".d% "
    let ci = c1000 / 1000, cf = c1000 % 1000
    writeUInt(ci, into: buf, at: &i)
    buf[i] = 0x2E; i += 1
    let cf1 = cf / 100, cfRem = cf - cf1 * 100, cf2 = cfRem / 10
    buf[i] = 48 &+ UInt8(cf1); buf[i + 1] = 48 &+ UInt8(cf2); buf[i + 2] = 48 &+ UInt8(cfRem - cf2 * 10)
    buf[i + 3] = 0x20; i += 4 // "ddd "
    writeUInt(h10 / 10, into: buf, at: &i)
    buf[i] = 0x2E; buf[i + 1] = 48 &+ UInt8(h10 % 10); buf[i + 2] = 0x29; i += 3 // ".d)"
    return i
  }
}

func formatted(_ c: V3) -> String {
  switch Prefs.shared.format { case 1: return rgbOf(c); case 2: return oklchOf(c); default: return hexOf(c) }
}

@inline(__always)
private func hexVal(_ u: UInt8) -> Int {
  if u >= 48 && u <= 57 { return Int(u - 48) }
  if u >= 65 && u <= 70 { return Int(u - 55) }
  if u >= 97 && u <= 102 { return Int(u - 87) }
  return -1
}

func fromHex(_ s: String) -> V3? {
  let u = s.utf8
  guard u.count == 7 else { return nil }
  var it = u.makeIterator()
  guard it.next() == 0x23 else { return nil }
  let r1 = hexVal(it.next()!), r0 = hexVal(it.next()!)
  let g1 = hexVal(it.next()!), g0 = hexVal(it.next()!)
  let b1 = hexVal(it.next()!), b0 = hexVal(it.next()!)
  guard (r1 | r0 | g1 | g0 | b1 | b0) >= 0 else { return nil }
  let inv255 = 1.0 / 255.0
  return (Double((r1 << 4) | r0) * inv255, Double((g1 << 4) | g0) * inv255, Double((b1 << 4) | b0) * inv255)
}

@inline(__always) func luma(_ c: V3) -> Double { 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2) }
// black or white text, whichever contrasts more (they tie at luminance 0.179)
let darkInk = NSColor(white: 0.08, alpha: 1)
let darkInkDetail = darkInk.withAlphaComponent(0.6)
let lightInk = NSColor.white
let lightInkDetail = NSColor.white.withAlphaComponent(0.6)
let scanInk = NSColor(white: 0.45, alpha: 1)
let scanInkDetail = scanInk.withAlphaComponent(0.6)
@inline(__always) func ink(_ c: V3) -> NSColor { luma(c) > 0.179 ? darkInk : lightInk }
@inline(__always) func ns(_ c: V3) -> NSColor { NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1) }
func toClipboard(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
@inline(__always) func recentHex() -> [String] { Prefs.shared.recent }
func remember(_ c: V3) {
  let h = hexOf(c)
  let next = Array(([h] + Prefs.shared.recent.filter { $0 != h }).prefix(8))
  Prefs.shared.recent = next
  defaults.set(next, forKey: "recent")
}
func mean(_ a: [V3]) -> V3 {
  var sx = 0.0, sy = 0.0, sz = 0.0
  for v in a { sx += v.0; sy += v.1; sz += v.2 }
  let inv = 1.0 / Double(max(a.count, 1))
  return (sx * inv, sy * inv, sz * inv)
}
@inline(__always) func ease(_ x: Double) -> Double { let c = max(0.0, min(1.0, x)); return c * c * (3.0 - 2.0 * c) }

// MARK: the light: Metal in extended dynamic range, so the screen can shine brighter than white
let fallbackMSL = """
#include <metal_stdlib>
using namespace metal;
struct U { float4 bg; float glowI, invRx, invRy, halfW, height, p0, p1, p2; };
struct VO { float4 pos [[position]]; float2 q; };
vertex VO v(uint i [[vertex_id]], constant U& u [[buffer(0)]]) {
  constexpr float2 p[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
  VO o; o.pos = float4(p[i], 0, 1);
  o.q = float2(p[i].x * u.halfW * u.invRx, (0.5f - p[i].y * 0.5f) * u.height * u.invRy);
  return o;
}
fragment half4 f(VO in [[stage_in]], constant U& u [[buffer(0)]]) {
  float r2 = dot(in.q, in.q);
  half g = half(u.glowI * (fast::exp(-r2) + 0.18f * fast::exp(-fast::sqrt(r2) * 0.45454545f)));
  half a = saturate(g * 3.0h);
  return half4(half3(u.bg.rgb) * (1.0h - a) + (1.0h + g) * a * half3(1.0h, 0.985h, 0.95h), 1.0h);
}
"""

struct LightUniforms {
  var bg: SIMD4<Float>
  var glowI: Float
  var invRx: Float
  var invRy: Float
  var halfW: Float
  var height: Float
  var pad0: Float = 0
  var pad1: Float = 0
  var pad2: Float = 0
}

struct RenderKey: Equatable {
  var r, g, b, glowI, glowR, flood: Double
  var w, h, scale: CGFloat
}

enum GPU {
  // the GPU driving the built-in screen, so a dual-GPU Intel MacBook Pro doesn't wake its discrete one
  static let device = builtInDisplayID().flatMap { CGDirectDisplayCopyCurrentMetalDevice($0) } ?? MTLCreateSystemDefaultDevice()!
  static let queue = device.makeCommandQueue()!
  static let pipe: MTLRenderPipelineState = {
    let lib: MTLLibrary
    if let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
       let prebuilt = try? device.makeLibrary(URL: url) {
      lib = prebuilt
    } else {
      lib = try! device.makeLibrary(source: fallbackMSL, options: nil)
    }
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = lib.makeFunction(name: "v"); d.fragmentFunction = lib.makeFunction(name: "f")
    d.colorAttachments[0].pixelFormat = .rgba16Float
    return try! device.makeRenderPipelineState(descriptor: d)
  }()
}

final class LightView: NSView {
  // The light view renders only a flat HDR flood or a wide Gaussian glow (sigma >= 70pt), so 0.5x point resolution
  // upscaled bilinearly by CoreAnimation is visually identical (< 0.0006 RMS) at 1/16 the pixels and VRAM on Retina.
  static let renderScale: CGFloat = 0.5
  let ml = CAMetalLayer()
  private let rp = MTLRenderPassDescriptor()
  private var lastKey: RenderKey?
  private var lastSize: CGSize = .zero
  private var lastScale: CGFloat = 0

  override init(frame: NSRect) {
    super.init(frame: frame)
    ml.device = GPU.device; ml.pixelFormat = .rgba16Float; ml.wantsExtendedDynamicRangeContent = true
    ml.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    ml.framebufferOnly = true
    ml.magnificationFilter = .linear
    rp.colorAttachments[0].storeAction = .store
    layer = ml; wantsLayer = true
  }
  required init?(coder: NSCoder) { fatalError() }
  override func makeBackingLayer() -> CALayer { ml }

  // bg is sRGB; glow sizes in points
  func render(bg: V3, glowI: Double, glowR: Double, flood: Double) {
    let s = window?.backingScaleFactor ?? 2
    let size = bounds.size
    let key = RenderKey(r: bg.0, g: bg.1, b: bg.2, glowI: glowI, glowR: glowR, flood: flood, w: size.width, h: size.height, scale: s)
    guard key != lastKey else { return }                      // nothing changed: skip before lin() or Metal
    lastKey = key
    if size != lastSize || s != lastScale {
      lastSize = size; lastScale = s
      ml.contentsScale = s
      ml.drawableSize = CGSize(width: max(1, (size.width * Self.renderScale).rounded()), height: max(1, (size.height * Self.renderScale).rounded()))
    }
    guard let dr = ml.nextDrawable(), let cb = GPU.queue.makeCommandBuffer() else { return }
    let att = rp.colorAttachments[0]!
    att.texture = dr.texture

    if flood >= 0 {
      // Hardware tile clear for uniform HDR flood: zero shader execution
      att.loadAction = .clear
      att.clearColor = MTLClearColor(red: flood, green: flood, blue: flood, alpha: 1)
      guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
      enc.endEncoding()
    } else if glowI <= 0 {
      let lr = lin(bg.0), lg = lin(bg.1), lb = lin(bg.2)
      att.loadAction = .clear
      att.clearColor = MTLClearColor(red: lr, green: lg, blue: lb, alpha: 1)
      guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
      enc.endEncoding()
    } else {
      att.loadAction = .dontCare
      guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
      let dw = Float(dr.texture.width), dh = Float(dr.texture.height)
      let gR = Float(glowR) * Float(Self.renderScale)
      var u = LightUniforms(
        bg: SIMD4<Float>(Float(lin(bg.0)), Float(lin(bg.1)), Float(lin(bg.2)), 1),
        glowI: Float(glowI),
        invRx: 1.0 / (gR * 2.6),
        invRy: 1.0 / gR,
        halfW: dw * 0.5,
        height: dh
      )
      enc.setRenderPipelineState(GPU.pipe)
      enc.setVertexBytes(&u, length: MemoryLayout<LightUniforms>.stride, index: 0)
      enc.setFragmentBytes(&u, length: MemoryLayout<LightUniforms>.stride, index: 0)
      enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
      enc.endEncoding()
    }
    cb.present(dr); cb.commit()
  }
}

// MARK: zero-allocation sliding window & accumulators for 60Hz tick()
struct Ring30 {
  private var buf = ContiguousArray<Double>(repeating: 0, count: 30)
  private var head = 0
  var count = 0
  var minVal = 0.0
  var maxVal = 0.0

  mutating func reset() { head = 0; count = 0; minVal = 0; maxVal = 0 }
  mutating func reset(to y: Double) { head = 0; count = 1; buf[0] = y; minVal = y; maxVal = y }

  @inline(__always)
  mutating func push(_ y: Double) {
    if count < 30 {
      buf[count] = y
      if count == 0 { minVal = y; maxVal = y }
      else {
        if y < minVal { minVal = y }
        if y > maxVal { maxVal = y }
      }
      count += 1
    } else {
      let evicted = buf[head]
      buf[head] = y
      head = head == 29 ? 0 : head + 1
      var needMin = false, needMax = false
      if y <= minVal { minVal = y } else if evicted == minVal { needMin = true }
      if y >= maxVal { maxVal = y } else if evicted == maxVal { needMax = true }
      if needMin || needMax {
        var lo = buf[0], hi = buf[0]
        for i in 1..<30 {
          let v = buf[i]
          if v < lo { lo = v }
          if v > hi { hi = v }
        }
        minVal = lo; maxVal = hi
      }
    }
  }
}

struct DeltaRing8 {
  private var buf = ContiguousArray<Double>(repeating: 0, count: 8)
  private var head = 0
  private var count = 0

  mutating func reset(to v: Double) { buf[0] = v; head = 1; count = 1 }
  @inline(__always)
  mutating func push(_ v: Double) {
    buf[head] = v
    head = (head + 1) & 7
    if count < 8 { count += 1 }
  }
  @inline(__always)
  func emptyBaseline(extra: Double?) -> Double {
    var s0 = Double.infinity, s1 = Double.infinity
    for i in 0..<count {
      let v = buf[i]
      if v < s0 { s1 = s0; s0 = v } else if v < s1 { s1 = v }
    }
    var n = count
    if let e = extra {
      n += 1
      if e < s0 { s1 = s0; s0 = e } else if e < s1 { s1 = e }
    }
    return n >= 3 ? s1 : s0
  }
}

struct SampleAccum {
  var sx = 0.0, sy = 0.0, sz = 0.0
  var n = 0
  @inline(__always) mutating func add(_ v: V3) { sx += v.0; sy += v.1; sz += v.2; n += 1 }
  @inline(__always) mutating func reset() { sx = 0; sy = 0; sz = 0; n = 0 }
  @inline(__always) func avg() -> V3 { let inv = 1.0 / Double(max(n, 1)); return (sx * inv, sy * inv, sz * inv) }
}

// MARK: the reader: the one screen
final class KeyWindow: NSWindow {
  var onKey: (NSEvent) -> Void = { _ in }
  override var canBecomeKey: Bool { true }
  override func keyDown(with e: NSEvent) { onKey(e) }
}

// Cached fonts so say() never allocates NSFont objects on updates
let titleRegularFont = NSFont.systemFont(ofSize: 30, weight: .semibold)
let titleValueLargeFont = NSFont.monospacedSystemFont(ofSize: 64, weight: .medium)
let titleValueSmallFont = NSFont.monospacedSystemFont(ofSize: 44, weight: .medium)
let detailFont = NSFont.systemFont(ofSize: 15)

// How it knows something is there (nocamera's logic, kept whole since its thresholds were tuned on hardware):
// `room` is the sensor's level with nothing close. In a dim room, something held to the glass bounces the screen's
// glow back and the level rises well above the room. In a lit room it can block as much room light as it bounces
// back, so two more signs count: a deep fall (the sensor covered), and a probe: every 1.3 s the glow brightens for a
// moment, which room light ignores but light bounced off something on the glass follows.
// Once something is there and steady: hold 0.45 s, then scan: bright white, a black blink (the room alone), white
// again. White minus black is the object's own color. After a reading it waits for the thing to be taken away.
final class Reader {
  enum Phase { case watching, hold, scan, fill }
  enum Lock { case rise, cover, probe }
  let STEP0 = 0.55, STEP1 = 0.45, STEP2 = 0.45, RAMP = 0.12, TAIL = 0.2, HOLD = 0.45, FILL = 0.35, PROBE = 0.6
  // asks for more light than any screen can give, so it gets each one's own maximum (PROLED goes past 16x)
  let PEAK: Double
  let canBoost = getBrightness != nil && setBrightness != nil
  var restoreBrightness: Float?, firstRun: Bool
  let bezel = hasBezel()
  var needEmpty = false, pendingLeak: V3 = (0, 0, 0)        // calibrating: an empty scan comes before the white paper

  let win: KeyWindow, light: LightView
  let title = NSTextField(labelWithString: ""), detail = NSTextField(labelWithString: "")
  let sensor: Sensor?, screenID: CGDirectDisplayID, opened: Double
  var timer: Timer?, closed = false
  let onClose: (Reader) -> Void

  var phase = Phase.watching, t0: Double, lockKind = Lock.rise, byKey = false, measureNow = false, settingWhite: Bool
  var room = -1.0, recent = Ring30(), near = 0, armed = true, awayFrames = 0, fails = 0, hint = ""
  var liftHintAt = Double.infinity, lastCancel = -Double.infinity, cooldownUntil: Double, msgUntil = Double.infinity
  var s0 = SampleAccum(), s1 = SampleAccum(), s2 = SampleAccum()
  var chip: V3?, chipNote = "", bg: V3 = (1, 1, 1), newC: V3 = (1, 1, 1)
  var sawColor = false, noColor = false, dim = false, bright = -1.0, lastBrightCheck = -Double.infinity
  var probeAt: Double, probePreSum = 0.0, probePreCount = 0, probeTopSum = 0.0, probeTopCount = 0
  var probeDeltas = DeltaRing8()
  var probeCalibrated = false, probeLast = 0.0, probeBase = 0.0, probeStrong = false
  var hits = 0, nopes = 0, lastProbe: Bool?, probeSaysThere = false

  // Cached label state to make say() an instant no-op when unchanged
  private var lastTitleText = "", lastDetailText = "", lastTitleFont: NSFont?
  private var lastTitleColor: NSColor?

  @inline(__always) var lit: Bool { room >= 25 }
  @inline(__always) var presentLine: Double { max(room * 1.8, room + 10) }
  @inline(__always) var awayLine: Double { max(room * 1.35, room + 5) }
  @inline(__always) var coverLine: Double { lit ? room * 0.45 : -1 }
  @inline(__always) var probing: Bool { phase == .watching && lit && !dim }

  init(calibrating: Bool, firstRun: Bool = false, onClose: @escaping (Reader) -> Void) {
    let now = CACurrentMediaTime()
    self.opened = now; self.t0 = now; self.cooldownUntil = now + 0.6; self.probeAt = now
    self.onClose = onClose; settingWhite = calibrating; needEmpty = calibrating; self.firstRun = firstRun
    let builtIn = builtInScreen(), screen = builtIn ?? NSScreen.main ?? NSScreen.screens[0]
    let hr = Double(builtIn?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
    PEAK = max(16, hr * 1.25)
    screenID = displayID(screen)
    sensor = builtIn == nil ? nil : Sensor()
    win = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    win.setFrame(screen.frame, display: false)
    win.level = .screenSaver; win.backgroundColor = .white; win.isReleasedWhenClosed = false
    win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    let W = screen.frame.width, y = round(screen.frame.height * 0.36)
    let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
    light = LightView(frame: root.bounds)
    root.addSubview(light)
    title.frame = NSRect(x: 0, y: y, width: W, height: 40); detail.frame = NSRect(x: 0, y: y - 30, width: W, height: 22)
    title.alignment = .center; detail.alignment = .center
    root.addSubview(title); root.addSubview(detail)
    detail.font = detailFont
    win.contentView = root
    win.onKey = { [weak self] in self?.key($0) }

    if builtIn == nil { say("Open your MacBook's lid", "It reads the light sensor next to the camera") }
    else if sensor == nil { say("No light sensor to read", "It needs a MacBook with True Tone") }
    else {
      rest()
      let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
      RunLoop.main.add(t, forMode: .common); timer = t
    }
    light.render(bg: bg, glowI: sensor == nil ? 0 : 1.4, glowR: 92, flood: -1)
    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
    NSApp.presentationOptions = [.hideDock, .hideMenuBar]       // nothing of the system's drawn near the sensor
    NSCursor.setHiddenUntilMouseMoves(true)
    // without focus Esc can't reach it, and nothing else can close a window over everything: never leave it stuck
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in if !NSApp.isActive { self?.close() } }
  }

  func close() {
    guard !closed else { return }
    closed = true; timer?.invalidate(); timer = nil; unboost()
    NSApp.presentationOptions = []; win.orderOut(nil); onClose(self)
  }

  // full brightness for the scan, the user's setting back right after
  func boost() {
    guard canBoost, restoreBrightness == nil, let get = getBrightness, let set = setBrightness else { return }
    var b: Float = 0
    if get(screenID, &b) == 0, set(screenID, 1) == 0 { restoreBrightness = b }
  }
  func unboost() {
    if let b = restoreBrightness, let set = setBrightness { _ = set(screenID, b) }
    restoreBrightness = nil
  }

  func key(_ e: NSEvent) {
    let k = e.charactersIgnoringModifiers?.lowercased() ?? ""
    if e.modifierFlags.contains(.command) {
      if k == "c", let c = chip { toClipboard(formatted(c)); chipNote = "Copied"; if phase == .watching && msgUntil == .infinity { rest() } }
      else if k == "w" { close() }
      else if k == "q" { NSApp.terminate(nil) }
    } else if e.keyCode == 53 {                                              // esc
      if firstRun && settingWhite { skipFirstWhite() } else { close() }
    }
    else if k == " ", sensor != nil, !dim, !noColor, phase == .watching || phase == .hold { measureNow = true }
  }

  // MARK: words
  func say(_ t: String, _ d: String = "", value: Bool = false, color: NSColor? = nil) {
    let k = color ?? chip.map(ink) ?? darkInk
    let font = value ? (t.count > 8 ? titleValueSmallFont : titleValueLargeFont) : titleRegularFont
    if t != lastTitleText || font !== lastTitleFont || k !== lastTitleColor {
      lastTitleText = t; lastTitleFont = font
      title.font = font; title.textColor = k; title.stringValue = t
      title.setFrameSize(NSSize(width: title.frame.width, height: title.fittingSize.height))   // bottom stays put, just above the detail
    }
    if d != lastDetailText || k !== lastTitleColor {
      lastDetailText = d; lastTitleColor = k
      let dk = k === darkInk ? darkInkDetail : k === lightInk ? lightInkDetail : k === scanInk ? scanInkDetail : k.withAlphaComponent(0.6)
      detail.textColor = dk; detail.stringValue = d
    }
  }
  // what the screen says when nothing is happening
  func rest() {
    if let c = chip { say(formatted(c), chipNote, value: true) }
    else if needEmpty { say("Keep the top of the screen clear", firstRun ? "Setting up this Mac so colors read true · esc skips" : "Measuring the screen's own light first") }
    else if settingWhite && firstRun { say(bezel ? "Now hold white paper over the camera" : "Now hold white paper to the top of the screen", "Once for this Mac, so colors read true · esc skips") }
    else if settingWhite { say(bezel ? "Hold white paper over the camera" : "Hold white paper to the top of the screen", "Every color is then measured against it") }
    else if bezel { say("Hold something over the camera", "Cover it and the top edge of the screen · approximate on Macs without a notch") }
    else { say("Hold something to the top of the screen", "Press it flat on the glass, where it glows") }
  }
  func note(_ t: String, _ d: String) { say(t, d); msgUntil = CACurrentMediaTime() + 3 }
  func skipFirstWhite() {
    defaults.set(true, forKey: "whiteAsked"); Prefs.shared.whiteAsked = true
    firstRun = false; settingWhite = false; needEmpty = false; backToWatching(cool: 0.3)
  }

  // MARK: the probe (lit rooms): the reading just before the glow brightens against the reading at its peak
  @inline(__always)
  func probeLevel(_ now: Double) -> Double {
    guard probing else { return 0 }
    let x = now - probeAt
    guard x >= 0, x <= PROBE else { return 0 }
    let s = sin(.pi * x / PROBE); return s * s
  }
  @inline(__always) func inProbe(_ now: Double) -> Bool { let x = now - probeAt; return x >= -0.02 && x < PROBE + 0.3 }
  @inline(__always) func resetProbe(_ at: Double) { probeAt = at; probePreSum = 0; probePreCount = 0; probeTopSum = 0; probeTopCount = 0; hits = 0; nopes = 0; lastProbe = nil; probeSaysThere = false }
  // returns whether something is there, once per probe
  func probe(_ now: Double, _ y: Double) -> Bool? {
    let x = now - probeAt
    if x >= -0.2 && x < 0 { probePreSum += y; probePreCount += 1 }
    else if x >= 0.22 && x < 0.4 { probeTopSum += y; probeTopCount += 1 }
    else if x >= PROBE + 0.1 {
      probeAt = now + 0.6
      let pc = probePreCount, tc = probeTopCount
      let ps = probePreSum, ts = probeTopSum
      probePreSum = 0; probePreCount = 0; probeTopSum = 0; probeTopCount = 0
      guard pc >= 6, tc >= 6 else { return nil }
      let b = ps / Double(pc), t = ts / Double(tc)
      let d = max(0, t - b)
      probeBase = b; probeLast = d; probeDeltas.push(d)
      // what a probe adds with nothing there: the second smallest of the last eight (at most 10% until a scan confirms)
      let empty = probeDeltas.emptyBaseline(extra: probeCalibrated ? nil : 0.1 * b)
      probeStrong = d > empty * 3 + max(6, 0.15 * b)
      return d > empty * 2 + max(4, 0.12 * b)
    }
    return nil
  }

  // MARK: the loop, 60 times a second while open
  func backToWatching(cool: Double) {
    let now = CACurrentMediaTime()
    unboost(); phase = .watching; near = 0; bg = chip ?? (1, 1, 1); recent.reset(); measureNow = false; hint = ""
    cooldownUntil = now + cool; resetProbe(now + cool + 0.3); rest()
  }

  func tick() {
    guard let v = sensor?.read() else { return }
    let now = CACurrentMediaTime(), e = now - t0, y = v.1
    // Only poll brightness via DisplayServices IPC when brightness boost isn't available
    if !canBoost && (now - lastBrightCheck) > 0.25 { lastBrightCheck = now; bright = brightness(screenID) ?? -1 }
    var glowI = (chip == nil ? 1.4 : 0.5) + probeLevel(now) * (chip == nil ? 2.4 : 1.2), glowR = chip == nil ? 92.0 : 70.0, flood = -1.0
    defer { if !closed { light.render(bg: bg, glowI: glowI, glowR: glowR, flood: flood) } }

    // a sensor still reading no color after 4 s of a lit page only measures brightness (a Mac without True Tone)
    if v.0 + v.1 + v.2 > 0 { sawColor = true; if noColor { noColor = false; rest() } }
    else if !sawColor && (now - opened) > 4 && !(!canBoost && bright >= 0 && bright < 0.45) {
      if !noColor { noColor = true; say("This Mac's light sensor can't see color", "It needs a MacBook with True Tone") }
      return
    }
    if now > msgUntil && phase == .watching { msgUntil = .infinity; rest() }

    switch phase {
    case .watching, .hold:
      // too dim to light anything (blocks below 45%, clears at 50%, so it can't flicker at the line)
      if !canBoost && bright >= 0 && (bright < 0.45 || (dim && bright < 0.5)) {
        if !dim { dim = true; msgUntil = .infinity; phase = .watching }
        say("Turn the brightness up", "It needs at least half · now \(Int((bright * 100).rounded()))%")
        near = 0; measureNow = false; break
      }
      if dim { dim = false; room = -1; cooldownUntil = now + 0.8; resetProbe(now + 1.1); rest(); break }
      if now < cooldownUntil { break }
      if needEmpty && phase == .watching { measureNow = true }
      if room < 0 { room = y; recent.reset(to: y) }
      var probeLock = false
      if probing {
        if let there = probe(now, y) {
          hits = there ? hits + 1 : 0; nopes = there ? 0 : nopes + 1; lastProbe = there
          probeSaysThere = hits >= 2 || (there && probeStrong)
          // the level says something is there but two probes find nothing: the room's own light changed
          if !there && nopes >= 2 && ((y < coverLine && !armed) || y > presentLine) {
            room = y; recent.reset(to: y); if !armed { armed = true; fails = 0 }
          }
          probeLock = there && probeStrong && armed && (now - lastCancel) > 0.6
        }
        if probeSaysThere && abs(y - probeBase) > 0.35 * probeBase + 3 { probeSaysThere = false; hits = 0 }
      } else if phase == .watching {
        if probeAt < now + 0.3 { probeAt = now + 0.3 }
        probePreSum = 0; probePreCount = 0; probeTopSum = 0; probeTopCount = 0; probeSaysThere = false; hits = 0
      }
      // while a probe brightens the glow, its own light reaches the sensor, so the level means nothing until it's over
      let quiet = !(probing && inProbe(now))
      if quiet { recent.push(y) }
      let low = y < coverLine
      let present = y > presentLine || low || probeSaysThere, away = y < awayLine && !low
      if quiet && phase == .watching {
        if y < room && !low && !lit { room += 0.15 * (y - room) }        // darker: follow quickly (dim rooms)
        else if away { room += 0.02 * (y - room) }                       // follow the room while nothing is close
        else if !present { room += 0.002 * (y - room) }                  // and, slowly, a room that got brighter
      }
      let lo = recent.minVal, hi = recent.maxVal, steady = recent.count >= 20 && hi - lo < max(0.25 * hi, 1.5)
      if quiet { awayFrames = away ? awayFrames + 1 : 0 }
      // taken away for 0.3 s (and in a lit room the last probe agrees): ready for the next thing
      if !armed && awayFrames > 18 && (!lit || lastProbe == false) { armed = true; fails = 0 }
      // never stuck: still "there" 5 s after the hint, unchanged, and no probe agrees, so the room level is wrong
      if !armed && present && steady && now > liftHintAt + 5 && !probeSaysThere {
        room = y; armed = true; fails = 0; liftHintAt = .infinity
      }
      if phase == .watching {
        if quiet { near = armed && present && steady ? near + 1 : 0 } else if probeSaysThere && armed { near += 1 }
        if probeLock || (near > 12 && (now - lastCancel) > 0.6) || measureNow {
          lockKind = probeLock ? .probe : y > presentLine ? .rise : low ? .cover : .probe; byKey = measureNow && !probeLock
          phase = .hold; t0 = now; msgUntil = .infinity; hint = ""
          say(needEmpty ? "Keep it clear" : settingWhite ? "Hold the paper still" : "Hold still")
        }
      } else if !measureNow && ((lockKind == .rise && y < room + 0.8 * (presentLine - room)) || (lockKind == .cover && y > room * 0.8)) {
        phase = .watching; near = 0; lastCancel = now; rest()                 // pulled away before the scan
      } else if e > HOLD {
        measureNow = false; phase = .scan; t0 = now; s0.reset(); s1.reset(); s2.reset(); boost()
        say("Reading", color: scanInk)                                       // gray reads on the white and the black
      }
      var h = ""
      if phase == .watching && msgUntil == .infinity {
        h = !armed ? (present && now > liftHintAt ? "lift" : "") : (present && !steady ? "still" : "")
      }
      if h != hint {
        hint = h
        if h == "lift" { say("Take it away to read the next one") } else if h == "still" { say("Hold it still") } else if phase == .watching { rest() }
      }
      if phase == .hold { let p = min(1.0, e / HOLD); glowI += 1.2 * p; glowR += 40.0 * p }   // the glow builds before the scan

    case .scan:
      glowI = 0
      let page = 1.0 / PEAK
      // white rising from the page past what the screen can show (it clips at its own peak), the blink, white again
      if e < STEP0 {
        flood = PEAK * (page + (1 - page) * ease(e / 0.3))
        if e > STEP0 - TAIL { s0.add(v) }
      } else if e < STEP0 + STEP1 {
        let x = e - STEP0
        flood = PEAK * (1 - ease(x / RAMP))
        if x > STEP1 - TAIL { s1.add(v) }
      } else if e < STEP0 + STEP1 + STEP2 {
        let x = e - (STEP0 + STEP1)
        flood = PEAK * ease(x / RAMP)
        if x > STEP2 - TAIL { s2.add(v) }
      } else {
        finishScan()
      }

    case .fill:
      let q = ease(e / FILL)
      bg = (1 + (newC.0 - 1) * q, 1 + (newC.1 - 1) * q, 1 + (newC.2 - 1) * q)
      glowI = 1.4 + (0.5 - 1.4) * q; glowR = 92 + (70 - 92) * q
      if e > FILL {
        bg = newC; chip = newC; remember(newC)
        if Prefs.shared.autoCopy { toClipboard(formatted(newC)); chipNote = "Copied" } else { chipNote = "⌘C to copy" }
        phase = .watching; near = 0; recent.reset(); hint = ""; resetProbe(now + 0.6); rest()
      }
    }
  }

  func finishScan() {
    unboost()
    let w1 = s0.avg(), b = s1.avg(), w2 = s2.avg()
    let w = ((w1.0 + w2.0) * 0.5, (w1.1 + w2.1) * 0.5, (w1.2 + w2.2) * 0.5)
    let raw = minus(w, b), drift = abs(w1.1 - w2.1) / max(w.1 - b.1, 1e-6)   // the two whites disagree: it moved
    if needEmpty { pendingLeak = raw; needEmpty = false; backToWatching(cool: 0.5); return }
    // calibrating, white paper must come back well above the empty screen's own light
    let L = settingWhite ? pendingLeak : leak(), ref = minus(whiteRef(), L), d = minus(raw, L)
    // shortcut: bezel threshold is a guess (paper barely beats the leak there), tune with real bezel-Mac readings
    if settingWhite ? d.1 < (bezel ? L.1 * 0.12 + 6 : L.1 * 0.25 + 10) : d.1 < ref.1 * 0.07 {
      room = -1                                                   // nothing was there after all: relearn the room
      if lockKind == .probe && !byKey { probeCalibrated = true; probeDeltas.reset(to: probeLast * 1.2) }
      backToWatching(cool: 1.2)
      if !canBoost && bright >= 0 && bright < 0.45 { note("Turn the brightness up", "The screen is too dim to light it") }
      else { note("Nothing came back", bezel ? "Cover the camera and the top edge of the screen. Very dark things can't be read." : "Press it flat where it glows. Very dark things can't be read.") }
      return
    }
    if drift > 0.3 {
      fails += 1; backToWatching(cool: 1.2)
      if fails >= 2 { armed = false; liftHintAt = CACurrentMediaTime() + 3; note("It kept moving", "Take it away, then hold it still") }
      else { note("It moved", "Keep it still. Trying again.") }
      return
    }
    fails = 0
    if settingWhite {
      store(raw, "white"); store(L, "leak"); defaults.set(true, forKey: "whiteAsked"); Prefs.shared.whiteAsked = true; settingWhite = false
      backToWatching(cool: 0.5); armed = false
      if firstRun { firstRun = false; note("White is set", "Now hold up anything"); return }   // straight on to reading
      note("White is set", "Every color is now measured against it")
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.close() }
      return
    }
    let now = CACurrentMediaTime()
    newC = rgb(d, ref); phase = .fill; t0 = now; chip = nil; bg = (1, 1, 1)
    armed = false; awayFrames = 0; liftHintAt = now + FILL + 3
    say("")
  }
}

// MARK: settings
struct SettingsView: View {
  @AppStorage("autoCopy") var autoCopy = true
  @AppStorage("format") var format = 0
  @AppStorage("white") var white = ""
  @State var atLogin = SMAppService.mainApp.status == .enabled
  let calibrate: () -> Void
  var body: some View {
    Form {
      Toggle("Copy to clipboard automatically", isOn: $autoCopy)
      Picker("Format", selection: $format) { Text("Hex").tag(0); Text("RGB").tag(1); Text("OKLCH").tag(2) }
      Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { on in
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {}
        atLogin = SMAppService.mainApp.status == .enabled
      }))
      LabeledContent {
        HStack {
          if !white.isEmpty { Button("Reset") { white = ""; defaults.removeObject(forKey: "leak"); Prefs.shared.white = nil; Prefs.shared.leakVal = nil } }
          Button("Calibrate…", action: calibrate)
        }
      } label: {
        Text("White point")
        Text(!white.isEmpty ? "Set from your white paper." : isXDR() ? "Factory, measured on an XDR MacBook Pro. Calibrate if colors look off."
             : "Not calibrated for this Mac, so colors may read dark. Calibrate with plain white paper.")
        if hasBezel() { Text("This Mac's light sensor sits above the screen, so readings are approximate. Macs with a notch read best.") }
      }
    }
    .formStyle(.grouped).frame(width: 420).fixedSize()
  }
}

// MARK: the menu bar
final class AppDelegate: NSObject, NSApplicationDelegate {
  var item: NSStatusItem!, reader: Reader?, settings: NSWindow?
  private var swatchCache: [String: NSImage] = [:]

  func applicationDidFinishLaunching(_ n: Notification) {
    defaults.register(defaults: ["autoCopy": true])
    _ = Prefs.shared
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    // the app's own glyph, as a template so the menu bar tints it; the SF Symbol if the bundle lacks it
    let glyph = Bundle.main.url(forResource: "menubar", withExtension: "svg").flatMap { NSImage(contentsOf: $0) }
    glyph?.size = NSSize(width: 18, height: 18); glyph?.isTemplate = true
    item.button?.image = glyph ?? NSImage(systemSymbolName: "eyedropper.halffull", accessibilityDescription: nil)
    item.button?.setAccessibilityLabel("NoCam Color: read a color")
    item.button?.target = self; item.button?.action = #selector(clicked)
    item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    let nc = NotificationCenter.default, wc = NSWorkspace.shared.notificationCenter
    // the reader covers everything, so it goes away the moment anything else takes over
    nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.reader?.close() }
    wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.reader?.close() }
    // also fires on every scan (the screen's HDR range changes), so act only when the built-in screen is gone
    nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
      if let r = self?.reader, r.sensor != nil, builtInScreen() == nil { r.close() }
    }
    DispatchQueue.global(qos: .utility).async { _ = GPU.pipe; _ = GPU.queue }   // warm Metal pipeline & queue on launch
  }

  @objc func clicked() {
    let e = NSApp.currentEvent
    if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
      item.menu = menu(); item.button?.performClick(nil); item.menu = nil
    } else { openReader() }
  }

  func openReader(calibrating: Bool = false) {
    reader?.close()
    let first = !calibrating && Prefs.shared.white == nil && !Prefs.shared.whiteAsked && !isXDR()
    reader = Reader(calibrating: calibrating || first, firstRun: first) { [weak self] r in if self?.reader === r { self?.reader = nil } }
  }

  func applicationWillTerminate(_ n: Notification) { reader?.close() }   // puts the brightness back

  private func swatchImage(_ hex: String, _ c: V3) -> NSImage {
    if let cached = swatchCache[hex] { return cached }
    if swatchCache.count >= 16 { swatchCache.removeAll(keepingCapacity: true) }
    let img = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { r in
      let p = NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 3.5, yRadius: 3.5)
      ns(c).setFill(); p.fill(); NSColor.separatorColor.setStroke(); p.lineWidth = 0.5; p.stroke(); return true
    }
    swatchCache[hex] = img
    return img
  }

  func menu() -> NSMenu {
    let m = NSMenu()
    for h in recentHex() {
      guard let c = fromHex(h) else { continue }
      let i = NSMenuItem(title: formatted(c), action: #selector(copyRecent(_:)), keyEquivalent: "")
      i.target = self; i.representedObject = h
      i.image = swatchImage(h, c)
      m.addItem(i)
    }
    if m.numberOfItems > 0 { m.addItem(.separator()) }
    m.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
    m.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    return m
  }

  @objc func copyRecent(_ i: NSMenuItem) { if let h = i.representedObject as? String, let c = fromHex(h) { toClipboard(formatted(c)) } }

  @objc func openSettings() {
    if settings == nil {
      let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView { [weak self] in self?.openReader(calibrating: true) }))
      w.title = "NoCam Color"; w.styleMask = [.titled, .closable]; w.isReleasedWhenClosed = false
      settings = w
    }
    settings?.center(); NSApp.activate(ignoringOtherApps: true); settings?.makeKeyAndOrderFront(nil)
  }
}

// MARK: self-check of the color math (run by build.sh)
if CommandLine.arguments.contains("--selftest") {
  precondition(hexOf(rgb(factoryWhite, factoryWhite)) == "#FFFFFF", "white paper reads white")
  let g = rgb((factoryWhite.0 / 2, factoryWhite.1 / 2, factoryWhite.2 / 2), factoryWhite)
  precondition(abs(byte(g.0) - byte(g.1)) <= 1 && abs(byte(g.1) - byte(g.2)) <= 1 && byte(g.1) == 188, "half white reads neutral gray")
  let big = rgb((factoryWhite.0 * 3, factoryWhite.1 * 3, factoryWhite.2 * 3), factoryWhite)
  precondition(hexOf(big) == "#FFFFFF", "brighter than white caps at white")
  let L: V3 = (50, 56, 45), W: V3 = (300, 330, 320)
  precondition(hexOf(rgb(minus(W, L), minus(W, L))) == "#FFFFFF" && hexOf(rgb(minus(L, L), minus(W, L))) == "#000000", "leak taken out")
  precondition(hexOf((1, 0, 0)) == "#FF0000" && rgbOf((1, 0, 0)) == "rgb(255, 0, 0)", "formats")
  precondition(oklchOf((1, 1, 1)) == "oklch(100.0% 0.000 0.0)", "oklch white: \(oklchOf((1, 1, 1)))")
  precondition(oklchOf((1, 0, 0)).hasPrefix("oklch(62.8% 0.258 29."), "oklch red: \(oklchOf((1, 0, 0)))")
  precondition(fromHex("#D42E3F").map(hexOf) == "#D42E3F" && fromHex("red") == nil, "hex round trip")
  precondition(ink((1, 1, 1)) != .white && ink((0, 0, 0)) == .white, "text contrast")
  print("selftest ok")
  exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
