// Normalize the bitmaps delivered by the designer into a macOS app icon.
//
//   swift scripts/make-icon.swift <.appiconset or .iconset directory>   // take the artwork per size
//   swift scripts/make-icon.swift <master.png>                          // one master serves every size
//
// Prefer directory mode: the designer usually supplies separately hand-sharpened 16/32 versions, and
// downsampling again from 1024 would throw that work away. Files in the directory are picked by the standard names
// icon_16x16.png / icon_32x32@2x.png.
//
// Every size goes through the same path: measure the tile's actual bounds -> crop -> scale to the target -> finish in
// the form the consumer wants (see IconStyle). The master's own drop shadow and background are always discarded,
// not extracted.
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let CORNER_RATIO: CGFloat = 0.2237         // corner radius / side length
let SIZES = [16, 32, 64, 128, 256, 512, 1024]

// Classic grid used by the legacy .icns: 824/1024 bleed + self-drawn drop shadow.
let TILE_RATIO: CGFloat = 824.0 / 1024.0
let SHADOW_DY: CGFloat = 10.0 / 1024.0
let SHADOW_BLUR: CGFloat = 20.0 / 1024.0
let SHADOW_ALPHA: CGFloat = 0.30

let ICONSET: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

/// The two consumers want two different forms of the artwork; this was found by measurement, not a design choice:
///
/// - `.modern` (-> Assets.car): **full square, opaque**. The system cuts the rounded corners. Handing it an image
///   whose corners are already cut and transparent makes macOS 26 judge it a legacy artwork and add a gray backing
///   plate, especially visible at 32/16.
/// - `.legacy` (-> AppIcon.icns): 824/1024 bleed + self-cut rounded corners + self-drawn drop shadow. This is the
///   classic form since Big Sur, used where the .icns is read directly.
enum IconStyle { case modern, legacy }

/// The appiconset's Contents.json. One PNG is referenced by multiple records (32 is both 16@2x and 32@1x).
let CONTENTS_JSON = """
{"images":[
 {"idiom":"mac","scale":"1x","size":"16x16","filename":"16.png"},
 {"idiom":"mac","scale":"2x","size":"16x16","filename":"32.png"},
 {"idiom":"mac","scale":"1x","size":"32x32","filename":"32.png"},
 {"idiom":"mac","scale":"2x","size":"32x32","filename":"64.png"},
 {"idiom":"mac","scale":"1x","size":"128x128","filename":"128.png"},
 {"idiom":"mac","scale":"2x","size":"128x128","filename":"256.png"},
 {"idiom":"mac","scale":"1x","size":"256x256","filename":"256.png"},
 {"idiom":"mac","scale":"2x","size":"256x256","filename":"512.png"},
 {"idiom":"mac","scale":"1x","size":"512x512","filename":"512.png"},
 {"idiom":"mac","scale":"2x","size":"512x512","filename":"1024.png"}
],"info":{"author":"imux","version":1}}
"""

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(("✗ " + msg + "\n").data(using: .utf8)!)
    exit(1)
}

// ── Pixel buffer ──────────────────────────────────────────────────────────────
/// RGBA8, non-premultiplied. Buffer row 0 = the top row of the image (flipped while drawing, see `init`).
struct Bitmap {
    var px: [UInt8]
    let w: Int, h: Int

    init(w: Int, h: Int) { self.w = w; self.h = h; px = [UInt8](repeating: 0, count: w * h * 4) }

    init(drawing image: CGImage, into size: Int) {
        self.init(w: size, h: size)
        px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: size, height: size,
                                      bitsPerComponent: 8, bytesPerRow: size * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { die("cannot create a \(size)px bitmap context") }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        flipVertically()
    }

    mutating func flipVertically() {
        let row = w * 4
        for y in 0 ..< h / 2 {
            let a = y * row, b = (h - 1 - y) * row
            for i in 0 ..< row { px.swapAt(a + i, b + i) }
        }
    }

    func at(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let i = (y * w + x) * 4
        return (px[i], px[i + 1], px[i + 2], px[i + 3])
    }

    /// Normalized luminance. Used to tell the tile (dark, solid) apart from a white background / soft shadow.
    func luma(_ x: Int, _ y: Int) -> CGFloat {
        let p = at(x, y)
        return (0.2126 * CGFloat(p.r) + 0.7152 * CGFloat(p.g) + 0.0722 * CGFloat(p.b)) / 255.0
    }

    func cgImage() -> CGImage {
        var copy = px
        let img: CGImage? = copy.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            return ctx.makeImage()
        }
        guard let out = img else { die("cannot build an image from the pixel buffer") }
        // The context above reads this top-down buffer bottom-up as CG does, so the result comes out upside down.
        return flipped(out)
    }
}

func flipped(_ image: CGImage) -> CGImage {
    let w = image.width, h = image.height
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { die("cannot create the flip context") }
    ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let out = ctx.makeImage() else { die("flip failed") }
    return out
}

// ── Downsampling ────────────────────────────────────────────────────────────────
/// Halve step by step until close to the target, then finish.
///
/// Shrinking from 1131px to 13px in one step, even with CG's high-quality interpolation, samples only a small patch
/// near the target grid and the detail is lost before it arrives. Halving step by step makes every step take all
/// the pixels of the previous level into the sampling, so small sizes keep a bit more structure. The scaling is
/// non-uniform because the master's tile is not square, see normalize.
func downscale(_ image: CGImage, toSquare target: Int) -> CGImage {
    func step(_ src: CGImage, _ w: Int, _ h: Int) -> CGImage {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { die("cannot create a \(w)×\(h) scaling context") }
        ctx.interpolationQuality = .high
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { die("scaling failed") }
        return out
    }
    var cur = image
    while cur.width / 2 > target && cur.height / 2 > target {
        cur = step(cur, cur.width / 2, cur.height / 2)
    }
    return step(cur, target, target)
}

// ── Continuous-corner mask ──────────────────────────────────────────────────────────
/// Use CALayer's `.continuous` to get the system's real continuous corners instead of assembling arcs ourselves.
func squircleAlpha(size: Int) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: size * size * 4)
    buf.withUnsafeMutableBytes { p in
        guard let ctx = CGContext(data: p.baseAddress, width: size, height: size,
                                  bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { die("cannot create the mask context") }
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        layer.backgroundColor = NSColor.white.cgColor
        layer.cornerRadius = CGFloat(size) * CORNER_RATIO
        layer.cornerCurve = .continuous
        layer.render(in: ctx)
    }
    return stride(from: 3, to: buf.count, by: 4).map { buf[$0] }
}

// ── Master normalization ────────────────────────────────────────────────────────────
/// Measure the tile's actual bounds.
///
/// Which criterion to use depends on what the background **measures** as, no assumptions:
/// - Transparent background -> find the solid area by alpha. The master's own shadow/glow is semi-transparent and is
///   filtered out by the threshold.
/// - Opaque background (white and the like) -> find it by "dark and solid". Soft shadows are bright enough to fall
///   outside the threshold.
///
/// Both scan the whole image. Scanning only the center row/column would be misled by content crossing the center.
func detectTile(_ bm: Bitmap) -> (rect: CGRect, solidAlpha: Int) {
    let corners = [(0, 0), (bm.w - 1, 0), (0, bm.h - 1), (bm.w - 1, bm.h - 1)]
    let transparentBG = corners.allSatisfy { bm.at($0.0, $0.1).a < 16 }
    var maxA = 0
    for y in stride(from: 0, to: bm.h, by: 2) {
        for x in stride(from: 0, to: bm.w, by: 2) { maxA = max(maxA, Int(bm.at(x, y).a)) }
    }
    let aThreshold = transparentBG ? UInt8(Double(maxA) * 0.98) : 200
    func isTile(_ x: Int, _ y: Int) -> Bool {
        let solid = bm.at(x, y).a >= aThreshold
        return transparentBG ? solid : (solid && bm.luma(x, y) < 0.5)
    }
    var x0 = bm.w, y0 = bm.h, x1 = -1, y1 = -1
    for y in 0 ..< bm.h {
        for x in 0 ..< bm.w where isTile(x, y) {
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        }
    }
    guard x1 >= x0, y1 >= y0 else {
        die("no solid tile found in the master (background \(transparentBG ? "transparent" : "opaque"), peak alpha \(maxA)). Please check manually.")
    }
    let rect = CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)

    // What the solid area's alpha actually is: do not assume 255. The master may carry a slight overall
    // translucency, which would let the background show through when the icon sits on the Dock. Take the median of
    // the grid after insetting 20%.
    var samples: [Int] = []
    let ix = Int(rect.width * 0.2), iy = Int(rect.height * 0.2)
    for y in stride(from: y0 + iy, to: y1 - iy, by: max(1, Int(rect.height) / 32)) {
        for x in stride(from: x0 + ix, to: x1 - ix, by: max(1, Int(rect.width) / 32)) {
            let a = Int(bm.at(x, y).a); if a > 200 { samples.append(a) }
        }
    }
    samples.sort()
    let solid = samples.isEmpty ? 255 : samples[samples.count / 2]
    return (rect, solid)
}

/// Read an image, measure its tile and crop it out.
func prepare(_ image: CGImage, label: String) -> (art: CGImage, solidAlpha: Int) {
    // Read it once at the original pixels, only to measure the bounds.
    var probe = Bitmap(w: image.width, h: image.height)
    probe.px.withUnsafeMutableBytes { buf in
        guard let ctx = CGContext(data: buf.baseAddress, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { die("cannot create the probe context") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    probe.flipVertically()

    let (tile, solid) = detectTile(probe)
    let side = min(tile.width, tile.height)
    let ratio = CGFloat(tile.width) / CGFloat(tile.height)
    print("  \(label): \(image.width)×\(image.height) → tile \(Int(tile.width))×\(Int(tile.height))"
          + " (\(String(format: "%.1f%%", 100 * side / CGFloat(image.width))) of the canvas"
          + ", solid alpha \(solid)"
          + (abs(ratio - 1.0) > 0.002 ? String(format: ", distortion correction %.2f%%", abs(ratio - 1) * 100) : "")
          + ")")
    guard abs(ratio - 1.0) < 0.03 else { die("\(label): tile aspect ratio \(ratio) deviates from square by more than 3%. Please check manually.") }
    guard side > CGFloat(image.width) * 0.5 else { die("\(label): the tile covers only \(100 * side / CGFloat(image.width))% of the canvas, which is implausible.") }
    guard let cropped = image.cropping(to: tile) else { die("\(label): crop failed") }
    return (cropped, solid)
}

func loadImage(_ url: URL) -> CGImage {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else { die("cannot read: \(url.path)") }
    return img
}

/// Resolve the input into "which source image each size uses". In directory mode, look up by the standard iconset
/// names; in single-file mode every size shares the same one.
func resolveSources(_ input: URL) -> [Int: URL] {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: input.path, isDirectory: &isDir) else {
        die("input does not exist: \(input.path)")
    }
    if !isDir.boolValue { return Dictionary(uniqueKeysWithValues: SIZES.map { ($0, input) }) }

    // One size may have several candidate names (32 is both 16@2x and 32@1x); take the first hit.
    let candidates: [Int: [String]] = [
        16: ["icon_16x16.png"], 32: ["icon_32x32.png", "icon_16x16@2x.png"],
        64: ["icon_32x32@2x.png"], 128: ["icon_128x128.png"],
        256: ["icon_256x256.png", "icon_128x128@2x.png"],
        512: ["icon_512x512.png", "icon_256x256@2x.png"], 1024: ["icon_512x512@2x.png"],
    ]
    var out: [Int: URL] = [:]
    for size in SIZES {
        for name in candidates[size] ?? [] {
            let u = input.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path) { out[size] = u; break }
        }
        guard out[size] != nil else {
            die("the directory lacks a \(size)px source image (looked for \((candidates[size] ?? []).joined(separator: ", ")))")
        }
    }
    return out
}

// ── Single-size rendering ────────────────────────────────────────────────────────────
func renderIcon(tileArt: CGImage, solidAlpha: Int, fill: (r: Double, g: Double, b: Double),
                canvas C: Int, style: IconStyle) -> CGImage {
    // The legacy tile needs (C - T) to be even, otherwise the centering offset lands on a half pixel and the whole
    // image gets blurred by resampling, which is especially fatal at 16px. Of the two candidates, take the one
    // closer to the standard ratio.
    var T = C
    if style == .legacy {
        let ideal = CGFloat(C) * TILE_RATIO
        let lo = Int(ideal) - (C - Int(ideal)) % 2
        let hi = lo + 2
        T = abs(CGFloat(lo) - ideal) <= abs(CGFloat(hi) - ideal) ? lo : hi
    }
    var tile = Bitmap(drawing: downscale(tileArt, toSquare: T), into: T)

    // The buffer is **premultiplied**: applying a coverage factor must multiply all four channels together.
    // Multiplying only alpha leaves color components larger than alpha, an illegal premultiplied value that
    // CoreGraphics clamps, showing up as a bright fringe along the mask edge.
    // boost normalizes the alpha of the master's solid area to full: the master may carry a slight overall translucency.
    let boost = 255.0 / Double(max(solidAlpha, 1))
    let mask = style == .legacy ? squircleAlpha(size: T) : nil
    for i in 0 ..< T * T {
        var v = (0 ..< 4).map { min(255.0, Double(tile.px[i * 4 + $0]) * boost) }
        // The alpha of the master's solid area jitters between 252 and 254; lifting globally by the median still
        // leaves a batch at 254. Push each pixel that "should be solid" exactly to full: if not, the icon lets 0.4%
        // of the background show through on the Dock.
        // In premultiplied format, raising alpha must raise RGB proportionally, otherwise the color gets relatively darker.
        // Pixels below the threshold (anti-aliased edges) are left untouched.
        if v[3] >= 250, v[3] < 255 {
            let k = 255.0 / v[3]
            for c in 0 ..< 4 { v[c] = min(255.0, v[c] * k) }
        }
        if let mask { let m = Double(mask[i]) / 255.0; for c in 0 ..< 4 { v[c] *= m } }
        if style == .modern {
            // Lay an opaque base so the four canvas corners are solid too. The system cuts it back with its own
            // shape, so the padded part is never visible; it only lets the system recognize this as a modern artwork.
            let inv = 1.0 - v[3] / 255.0
            v[0] += fill.r * inv; v[1] += fill.g * inv; v[2] += fill.b * inv; v[3] = 255
        }
        for c in 0 ..< 4 { tile.px[i * 4 + c] = UInt8(min(255.0, v[c].rounded())) }
    }

    if style == .modern { return tile.cgImage() }

    guard let ctx = CGContext(data: nil, width: C, height: C, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { die("cannot create a \(C)px canvas") }
    let inset = (CGFloat(C) - CGFloat(T)) / 2
    let blur = CGFloat(C) * SHADOW_BLUR
    if blur >= 0.5 {   // at small sizes the shadow would only blur the edges, so skip drawing it
        ctx.setShadow(offset: CGSize(width: 0, height: -CGFloat(C) * SHADOW_DY), blur: blur,
                      color: NSColor(white: 0, alpha: SHADOW_ALPHA).cgColor)
    }
    ctx.draw(tile.cgImage(), in: CGRect(x: inset, y: inset, width: CGFloat(T), height: CGFloat(T)))
    guard let out = ctx.makeImage() else { die("\(C)px render failed") }
    return out
}

/// Take the average color just inside the artwork's four corners as the solid base color for `.modern`.
/// Inside is used because the corners themselves are transparent (the master is a rounded square).
func cornerFill(_ art: CGImage) -> (r: Double, g: Double, b: Double) {
    let n = 1024
    let bm = Bitmap(drawing: downscale(art, toSquare: n), into: n)
    let k = Int(Double(n) * 0.12)
    let pts = [(k, k), (n - 1 - k, k), (k, n - 1 - k), (n - 1 - k, n - 1 - k)]
    let px = pts.map { bm.at($0.0, $0.1) }
    let cnt = Double(px.count)
    return (px.reduce(0.0) { $0 + Double($1.r) } / cnt,
            px.reduce(0.0) { $0 + Double($1.g) } / cnt,
            px.reduce(0.0) { $0 + Double($1.b) } / cnt)
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { die("cannot write \(url.lastPathComponent)") }
    CGImageDestinationAddImage(dst, image, nil)
    guard CGImageDestinationFinalize(dst) else { die("write failed: \(url.lastPathComponent)") }
}

// ── Self-check ────────────────────────────────────────────────────────────────
var failures: [String] = []
func check(_ ok: Bool, _ label: String) {
    print(ok ? "  ✓ \(label)" : "  ✗ \(label)")
    if !ok { failures.append(label) }
}

// ── Main flow ────────────────────────────────────────────────────────────────
let args = CommandLine.arguments
guard args.count >= 2 else { die("usage: swift scripts/make-icon.swift <appiconset directory | master.png>") }
let input = URL(fileURLWithPath: args[1])
let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let assetsDir = repoRoot.appendingPathComponent("assets/icon")
try? FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

let sources = resolveSources(input)
let distinct = Set(sources.values).count
print("Source: \(input.lastPathComponent) (\(distinct > 1 ? "per-size artwork, \(distinct) distinct source images" : "one master serves every size"))")

print("\nMeasuring bounds:")
var art: [Int: (art: CGImage, solidAlpha: Int)] = [:]
for size in SIZES {
    art[size] = prepare(loadImage(sources[size]!), label: "\(size)px")
}
let fill = cornerFill(art[1024]!.art)
print(String(format: "base color = #%02X%02X%02X (taken just inside the corners of the 1024 artwork)", Int(fill.r), Int(fill.g), Int(fill.b)))

let work = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("imux-icon-\(ProcessInfo.processInfo.processIdentifier)")
let appiconset = work.appendingPathComponent("Assets.xcassets/AppIcon.appiconset")
let carOut = work.appendingPathComponent("out")
let iconset = work.appendingPathComponent("AppIcon.iconset")
for d in [appiconset, carOut, iconset] {
    try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
}

print("\nRendering:")
var modern: [Int: CGImage] = [:], legacy: [Int: CGImage] = [:]
for size in SIZES {
    let (a, solid) = art[size]!
    modern[size] = renderIcon(tileArt: a, solidAlpha: solid, fill: fill, canvas: size, style: .modern)
    legacy[size] = renderIcon(tileArt: a, solidAlpha: solid, fill: fill, canvas: size, style: .legacy)
    writePNG(modern[size]!, to: appiconset.appendingPathComponent("\(size).png"))
}
try! CONTENTS_JSON.write(to: appiconset.appendingPathComponent("Contents.json"),
                         atomically: true, encoding: .utf8)
for (name, size) in ICONSET { writePNG(legacy[size]!, to: iconset.appendingPathComponent(name)) }
print("  modern \(SIZES.count) images (-> Assets.car) / legacy \(ICONSET.count) images (-> AppIcon.icns)")
writePNG(legacy[1024]!, to: assetsDir.appendingPathComponent("imux-icon-1024.png"))

print("\nSelf-check:")
for size in SIZES {
    let m = Bitmap(drawing: modern[size]!, into: size)
    let l = Bitmap(drawing: legacy[size]!, into: size)
    let corners = [(0, 0), (size - 1, 0), (0, size - 1), (size - 1, size - 1)]
    check(modern[size]!.width == size && legacy[size]!.width == size, "\(size)px pixel size is correct")
    // The modern corners must be **opaque**: transparent corners are exactly the signal by which macOS 26 judges a
    // "legacy artwork" and adds a gray backing plate. This assertion guards the pitfall found by measurement.
    check(corners.allSatisfy { m.at($0.0, $0.1).a == 255 }, "\(size)px modern corners are opaque")
    check(corners.allSatisfy { l.at($0.0, $0.1).a == 0 }, "\(size)px legacy corners are transparent")
    let (mc, lc) = (m.at(size / 2, size / 2).a, l.at(size / 2, size / 2).a)
    check(mc == 255 && lc == 255, "\(size)px center is opaque (modern \(mc) / legacy \(lc))")
}

// macOS 26 renders a modern icon only when it finds CFBundleIconName + Assets.car.
// actool needs full Xcode, not the Command Line Tools; but it runs only once when the design changes, the output is
// committed to the repo and make-app.sh remains a plain cp, so the build chain is not pulled into Xcode.
print("\nCompiling artifacts:")
let actool = Process()
actool.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
actool.arguments = ["actool", work.appendingPathComponent("Assets.xcassets").path,
                    "--compile", carOut.path, "--app-icon", "AppIcon",
                    "--output-partial-info-plist", work.appendingPathComponent("partial.plist").path,
                    "--platform", "macosx", "--minimum-deployment-target", "14.0", "--errors"]
actool.standardOutput = FileHandle.nullDevice
try! actool.run(); actool.waitUntilExit()
check(actool.terminationStatus == 0, "actool exit code 0 (needs full Xcode, not the CLT)")
// Only actool's Assets.car is wanted. The .icns it also produces is made from the full-square artwork and would be
// a square-cornered block when used as a standalone .icns; we make our own from the legacy artwork.
let carDst = assetsDir.appendingPathComponent("Assets.car")
try? FileManager.default.removeItem(at: carDst)
let carOK = (try? FileManager.default.copyItem(at: carOut.appendingPathComponent("Assets.car"),
                                               to: carDst)) != nil

let icns = assetsDir.appendingPathComponent("AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try! iconutil.run(); iconutil.waitUntilExit()
check(iconutil.terminationStatus == 0, "iconutil exit code 0")

for (name, ok) in [("Assets.car", carOK), ("AppIcon.icns", true)] {
    let bytes = ((try? FileManager.default.attributesOfItem(
        atPath: assetsDir.appendingPathComponent(name).path))?[.size] as? Int) ?? 0
    check(ok && bytes > 10_000, "\(name) produced and non-empty (\(bytes / 1024) KB)")
}
try? FileManager.default.removeItem(at: work)

if failures.isEmpty {
    print("\nAll passed -> \(assetsDir.path)")
} else {
    die("\(failures.count) assertions failed: \(failures.joined(separator: ", "))")
}
