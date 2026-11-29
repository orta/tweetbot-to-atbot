// make-art.swift — draws the builder's artwork and writes it into builder/:
//
//   Atbotify.icns           the Make atbot app's icon (an "@" on Bluesky blue)
//   dmg-background.tiff     the release DMG's window: "drag Atbotify to Applications"
//                           (1x + 2x in one TIFF, which Finder picks between)
//
// The outputs are committed, so packaging and CI never run this. Re-run it after
// changing the drawing:
//
//   swift builder/make-art.swift            (add --preview <dir> to also write PNGs)
//
// Nothing here uses Tweetbot's artwork: atbot's own icon is recoloured from the user's
// copy at conversion time (builder/atbotify.swift, recolorAppIcon).
import AppKit

let builder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let previewDir: URL? = {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: "--preview"), i + 1 < a.count else { return nil }
    return URL(fileURLWithPath: a[i + 1])
}()

// The brand gradient, shared with atbot's recoloured icon (top -> bottom).
let blueTop = NSColor(srgbRed: 0x33 / 255.0, green: 0x93 / 255.0, blue: 0xFC / 255.0, alpha: 1)
let blueBottom = NSColor(srgbRed: 0x10 / 255.0, green: 0x63 / 255.0, blue: 0xEC / 255.0, alpha: 1)
let sparkleYellow = NSColor(srgbRed: 1.0, green: 0.85, blue: 0.30, alpha: 1)

/// Renders `draw` (in a `w`×`h` point space, origin bottom-left) at `scale` into an sRGB bitmap.
func render(_ w: CGFloat, _ h: CGFloat, scale: CGFloat, _ draw: () -> Void) -> CGImage {
    let pw = Int(w * scale), ph = Int(h * scale)
    let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: scale, y: scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("couldn't write \(url.path)") }
}

@discardableResult
func run(_ tool: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
    try! p.run(); p.waitUntilExit()
    if p.terminationStatus != 0 { fatalError("\(tool) \(args.joined(separator: " ")) failed") }
    return p.terminationStatus
}

/// A four-pointed sparkle centred on `c`, `r` from centre to tip.
func sparkle(_ c: NSPoint, _ r: CGFloat) -> NSBezierPath {
    let p = NSBezierPath(), k = r * 0.22
    p.move(to: NSPoint(x: c.x, y: c.y + r))
    p.curve(to: NSPoint(x: c.x + r, y: c.y), controlPoint1: NSPoint(x: c.x + k, y: c.y + k), controlPoint2: NSPoint(x: c.x + k, y: c.y + k))
    p.curve(to: NSPoint(x: c.x, y: c.y - r), controlPoint1: NSPoint(x: c.x + k, y: c.y - k), controlPoint2: NSPoint(x: c.x + k, y: c.y - k))
    p.curve(to: NSPoint(x: c.x - r, y: c.y), controlPoint1: NSPoint(x: c.x - k, y: c.y - k), controlPoint2: NSPoint(x: c.x - k, y: c.y - k))
    p.curve(to: NSPoint(x: c.x, y: c.y + r), controlPoint1: NSPoint(x: c.x - k, y: c.y + k), controlPoint2: NSPoint(x: c.x - k, y: c.y + k))
    p.close()
    return p
}

func roundedFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    guard let d = base.fontDescriptor.withDesign(.rounded) else { return base }
    return NSFont(descriptor: d, size: size) ?? base
}

// ---- the app icon (macOS 11 grid: an 824pt rounded square inside 1024) -------------
func drawIcon() {
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = 22; shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    blueBottom.setFill(); shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(starting: blueTop, ending: blueBottom)!.draw(in: shape, angle: -90)
    // a soft sheen fading out by the middle
    NSGradient(colorsAndLocations: (NSColor.white.withAlphaComponent(0.16), 0), (NSColor.white.withAlphaComponent(0), 0.55))!
        .draw(in: shape, angle: -90)

    // the "@", in white with a faint drop
    let at = NSAttributedString(string: "@", attributes: [.font: roundedFont(600, .heavy), .foregroundColor: NSColor.white])
    let sz = at.size()
    NSGraphicsContext.saveGraphicsState()
    let glyphShadow = NSShadow()
    glyphShadow.shadowColor = NSColor(srgbRed: 0.02, green: 0.18, blue: 0.45, alpha: 0.35)
    glyphShadow.shadowBlurRadius = 18; glyphShadow.shadowOffset = NSSize(width: 0, height: -8)
    glyphShadow.set()
    at.draw(at: NSPoint(x: 512 - sz.width / 2, y: 488 - sz.height / 2))
    NSGraphicsContext.restoreGraphicsState()

    // a little spark of "make"
    sparkleYellow.setFill(); sparkle(NSPoint(x: 762, y: 760), 92).fill()
    NSColor.white.withAlphaComponent(0.9).setFill(); sparkle(NSPoint(x: 690, y: 846), 34).fill()
}

func writeIcon() {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Atbotify-\(getpid()).iconset")
    try? FileManager.default.removeItem(at: tmp)
    try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                       ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
        writePNG(render(1024, 1024, scale: CGFloat(px) / 1024, drawIcon), tmp.appendingPathComponent("icon_\(name).png"))
    }
    run("/usr/bin/iconutil", ["-c", "icns", "-o", builder.appendingPathComponent("Atbotify.icns").path, tmp.path])
    if let dir = previewDir { writePNG(render(1024, 1024, scale: 1, drawIcon), dir.appendingPathComponent("Atbotify-icon.png")) }
    try? FileManager.default.removeItem(at: tmp)
    print("wrote builder/Atbotify.icns")
}

// ---- the DMG window (660×400; Finder puts the icons at (180, 190) and (480, 190)) ---
let dmgW: CGFloat = 660, dmgH: CGFloat = 400
func drawBackground() {
    NSGradient(starting: NSColor(srgbRed: 0.975, green: 0.982, blue: 0.992, alpha: 1),
               ending: NSColor(srgbRed: 0.905, green: 0.932, blue: 0.965, alpha: 1))!
        .draw(in: NSRect(x: 0, y: 0, width: dmgW, height: dmgH), angle: -90)

    let para = NSMutableParagraphStyle(); para.alignment = .center
    let title = NSAttributedString(string: "Drag Atbotify into Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 20, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0.10, green: 0.16, blue: 0.24, alpha: 1), .paragraphStyle: para])
    title.draw(in: NSRect(x: 0, y: dmgH - 70, width: dmgW, height: 30))

    // the arrow between the two icons (icon centres are 190pt from the top)
    let y = dmgH - 190
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 268, y: y)); arrow.line(to: NSPoint(x: 384, y: y))
    arrow.move(to: NSPoint(x: 362, y: y + 20)); arrow.line(to: NSPoint(x: 388, y: y)); arrow.line(to: NSPoint(x: 362, y: y - 20))
    arrow.lineWidth = 9; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
    blueBottom.withAlphaComponent(0.85).setStroke(); arrow.stroke()

    let note = NSAttributedString(string: "Then open it, point it at your Tweetbot and sign in with a Bluesky app password.", attributes: [
        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(srgbRed: 0.35, green: 0.42, blue: 0.50, alpha: 1), .paragraphStyle: para])
    note.draw(in: NSRect(x: 40, y: 42, width: dmgW - 80, height: 40))
}

func writeBackground() {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
    let one = tmp.appendingPathComponent("dmg-bg-\(getpid()).png"), two = tmp.appendingPathComponent("dmg-bg-\(getpid())@2x.png")
    writePNG(render(dmgW, dmgH, scale: 1, drawBackground), one)
    writePNG(render(dmgW, dmgH, scale: 2, drawBackground), two)
    // tiffutil keeps both resolutions in one file; Finder shows the 2x one on Retina.
    run("/usr/bin/tiffutil", ["-cathidpicheck", one.path, two.path, "-out", builder.appendingPathComponent("dmg-background.tiff").path])
    if let dir = previewDir { try? FileManager.default.copyItem(at: two, to: dir.appendingPathComponent("dmg-background@2x.png")) }
    try? FileManager.default.removeItem(at: one); try? FileManager.default.removeItem(at: two)
    print("wrote builder/dmg-background.tiff")
}

if let dir = previewDir { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
writeIcon()
writeBackground()
