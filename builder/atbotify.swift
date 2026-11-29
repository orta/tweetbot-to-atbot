// atbotify.swift — turns an installed Tweetbot into atbot, natively.
//
// Ports the whole pipeline (receipt/anti-tamper patch + LC_LOAD_DYLIB injection) to
// Swift and bundles the precompiled dylib, so an end user needs nothing but macOS —
// no Xcode, no Python, no LIEF, no Node. `ditto` and `codesign` ship with macOS.
//
// Build (by the project maintainer, into a universal binary):
//   swiftc -O -target arm64-apple-macos11 -o atbotify.arm64 builder/atbotify.swift
//   swiftc -O -target x86_64-apple-macos11 -o atbotify.x86  builder/atbotify.swift
//   lipo -create atbotify.arm64 atbotify.x86 -output atbotify
//
// Usage:
//   atbotify --tweetbot /Applications/Tweetbot.app --out ~/Applications/atbot.app \
//            --dylib ./libtweetbot-atproto.dylib \
//            --handle you.bsky.social --app-password xxxx-xxxx-xxxx-xxxx [--pds https://bsky.social]
//   atbotify --recolor-icon <atbot.app>   (only the icon step; build-and-inject.sh uses it)
//
// Without --pds, atbot finds the account's PDS from the handle (DID document) at login.

import AppKit

// ---- CLI ---------------------------------------------------------------------
func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: "--\(name)"), i + 1 < a.count else { return nil }
    return a[i + 1]
}
func die(_ msg: String) -> Never { FileHandle.standardError.write("✗ \(msg)\n".data(using: .utf8)!); exit(1) }
func step(_ msg: String) { print("→ \(msg)") }

// Line-buffer stdout: the GUI reads it through a pipe, where it would otherwise only
// arrive in one lump when the engine exits.
setvbuf(stdout, nil, _IOLBF, 0)
let fm = FileManager.default
if let app = arg("recolor-icon") { recolorAppIcon((app as NSString).expandingTildeInPath); exit(0) }
let tweetbot = arg("tweetbot") ?? "/Applications/Tweetbot.app"
guard let outPath = arg("out") else { die("--out <path to atbot.app> required") }
guard let dylibSrc = arg("dylib") else { die("--dylib <path to libtweetbot-atproto.dylib> required") }
let handle = arg("handle")
let appPassword = arg("app-password")
let pds = arg("pds")

let NEW_NAME = "atbot", NEW_ID = "io.orta.atbot", NEW_SCHEME = "atbot"
let INSTALL_PATH = "@executable_path/../Frameworks/libtweetbot-atproto.dylib"

guard fm.fileExists(atPath: tweetbot) else { die("Tweetbot not found at \(tweetbot)") }
guard fm.fileExists(atPath: dylibSrc) else { die("dylib not found at \(dylibSrc)") }

// ---- shell helpers -----------------------------------------------------------
@discardableResult
func run(_ launchPath: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: launchPath); p.arguments = args
    do { try p.run() } catch { die("failed to launch \(launchPath): \(error)") }
    p.waitUntilExit(); return p.terminationStatus
}

// ---- Mach-O: anti-tamper patch (port of patch-receipt.mjs, arm64 slice) -------
func arm64SliceOffset(_ data: Data) -> Int {
    func be32(_ o: Int) -> UInt32 { UInt32(data[o]) << 24 | UInt32(data[o+1]) << 16 | UInt32(data[o+2]) << 8 | UInt32(data[o+3]) }
    let top = be32(0)
    guard top == 0xcafebabe || top == 0xcafebabf else { return 0 } // thin
    let is64 = top == 0xcafebabf, n = Int(be32(4)); var p = 8, off = 0
    for _ in 0..<n {
        let cpu = be32(p)
        let o: Int = is64 ? Int((UInt64(be32(p+8)) << 32) | UInt64(be32(p+12))) : Int(be32(p+8))
        if cpu == 0x0100000c { off = o }
        p += is64 ? 32 : 20
    }
    return off
}
func le32(_ d: Data, _ o: Int) -> UInt32 { UInt32(d[o]) | UInt32(d[o+1]) << 8 | UInt32(d[o+2]) << 16 | UInt32(d[o+3]) << 24 }
func put32(_ d: inout Data, _ o: Int, _ v: UInt32) { d[o] = UInt8(v & 0xff); d[o+1] = UInt8((v >> 8) & 0xff); d[o+2] = UInt8((v >> 16) & 0xff); d[o+3] = UInt8((v >> 24) & 0xff) }

func patchReceipt(_ url: URL) {
    var d = try! Data(contentsOf: url)
    let slice = arm64SliceOffset(d)
    let NOP: UInt32 = 0xd503201f, RET: UInt32 = 0xd65f03c0
    let STP: UInt32 = 0xa9bf7bfd, MOVFP: UInt32 = 0x910003fd, MOVW0: UInt32 = 0x52800000
    func isBL(_ w: UInt32) -> Bool { (w >> 26) == 0x25 }

    // (1) receipt gate: b.ne (B.cond NE) just before _NSApplicationMain -> NOP
    let gate = slice + Int(0x100001ed4 - 0x100000000)
    let cur = le32(d, gate)
    if cur != NOP {
        if (cur & 0xff00001f) == 0x54000001 { put32(&d, gate, NOP); step("patched receipt gate -> NOP") }
        else { die(String(format: "unexpected 0x%x at receipt gate", cur)) }
    }
    // (2) watchdog kill-stubs by signature -> RET
    var stubs = 0, f = slice
    while f < slice + 0x180000 - 16 {
        if le32(d, f) == STP && le32(d, f+4) == MOVFP && le32(d, f+8) == MOVW0 && isBL(le32(d, f+12)) {
            put32(&d, f, RET); stubs += 1
        }
        f += 4
    }
    step("neutralized \(stubs) watchdog stub(s)")
    try! d.write(to: url)
}

// ---- Mach-O: inject LC_LOAD_DYLIB in place (port of inject-framework.mjs) ------
func injectFramework(_ url: URL, installPath: String) {
    var d = try! Data(contentsOf: url)
    func be32(_ o: Int) -> UInt32 { UInt32(d[o]) << 24 | UInt32(d[o+1]) << 16 | UInt32(d[o+2]) << 8 | UInt32(d[o+3]) }

    var slices: [Int] = []
    let top = be32(0)
    if top == 0xcafebabe || top == 0xcafebabf {
        let is64 = top == 0xcafebabf, n = Int(be32(4)); var p = 8
        for _ in 0..<n {
            let cpu = be32(p)
            let o: Int = is64 ? Int((UInt64(be32(p+8)) << 32) | UInt64(be32(p+12))) : Int(be32(p+8))
            if cpu == 0x0100000c || cpu == 0x01000007 { slices.append(o) }
            p += is64 ? 32 : 20
        }
    } else { slices = [0] }

    // LC_LOAD_DYLIB command bytes
    let pathBytes = Array(installPath.utf8)
    let cmdsize = ((24 + pathBytes.count + 1) + 7) / 8 * 8
    var cmd = Data(count: cmdsize)
    func cput32(_ o: Int, _ v: UInt32) { cmd[o] = UInt8(v & 0xff); cmd[o+1] = UInt8((v>>8) & 0xff); cmd[o+2] = UInt8((v>>16) & 0xff); cmd[o+3] = UInt8((v>>24) & 0xff) }
    cput32(0, 0x0c); cput32(4, UInt32(cmdsize)); cput32(8, 24); cput32(12, 2); cput32(16, 0x010000); cput32(20, 0x010000)
    for (i, b) in pathBytes.enumerated() { cmd[24 + i] = b }

    var injected = 0
    for slice in slices {
        guard le32(d, slice) == 0xfeedfacf else { continue }
        let ncmds = Int(le32(d, slice+16)), sizeofcmds = Int(le32(d, slice+20))
        let endLC = slice + 32 + sizeofcmds

        // idempotency + first-section offset
        var already = false, firstSect = Int.max, p = slice + 32
        for _ in 0..<ncmds {
            let c = le32(d, p), sz = Int(le32(d, p+4))
            if c == 0x0c { let no = Int(le32(d, p+8)); var s = p + no, e = s; while d[e] != 0 { e += 1 }
                if String(bytes: d[s..<e], encoding: .utf8) == installPath { already = true }; _ = s }
            if c == 0x19 { let ns = Int(le32(d, p+64)); var s = p+72; for _ in 0..<ns { let fo = Int(le32(d, s+48)); if fo > 0 { firstSect = min(firstSect, slice+fo) }; s += 80 } }
            p += sz
        }
        if already { injected += 1; continue }
        let ceil = firstSect == Int.max ? d.count : firstSect
        if ceil - endLC < cmdsize { die("slice @\(slice): not enough header padding (\(ceil - endLC) < \(cmdsize))") }

        for i in 0..<cmdsize { d[endLC + i] = cmd[i] }
        put32(&d, slice+16, UInt32(ncmds + 1))
        put32(&d, slice+20, UInt32(sizeofcmds + cmdsize))
        injected += 1
    }
    if injected == 0 { die("no slices injected into \(url.lastPathComponent)") }
    try! d.write(to: url)
    step("injected load command into \(url.lastPathComponent) (\(injected) slice(s))")
}

// ---- Info.plist editing ------------------------------------------------------
func editInfoPlist(_ path: String) {
    guard var plist = NSMutableDictionary(contentsOfFile: path) as? [String: Any] else { die("can't read Info.plist") }
    plist["CFBundleExecutable"] = NEW_NAME
    plist["CFBundleName"] = NEW_NAME
    plist["CFBundleDisplayName"] = NEW_NAME
    plist["CFBundleIdentifier"] = NEW_ID
    plist["CFBundleURLTypes"] = [["CFBundleURLName": NEW_ID, "CFBundleURLSchemes": [NEW_SCHEME]]]
    let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try! data.write(to: URL(fileURLWithPath: path))
}

// ---- icon: Tweetbot's artwork, on Bluesky blue -------------------------------
// atbot keeps Tweetbot's own icon, read from this copy, with its background moved from
// Tweetbot's pale sky blue toward Bluesky's blue. It's done here, on the user's Mac, like
// the rest of the transform, so Tapbots' artwork is never shipped. Only the background
// changes: pixels whose hue is blue and that are saturated enough, with the weight fading
// in at the edges so the eyes, the beak and their anti-aliasing keep their colours.
// Tweetbot's full-size icon lives in Assets.car (CFBundleIconName); AppIcon.icns only has
// 16 and 128 px. So this writes a complete AppIcon.icns and drops CFBundleIconName, which
// makes macOS use the icns.
func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t)
}
func hsvToRgb(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
    let c = v * s, hp = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
    let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1)), m = v - c
    let (r, g, b): (Double, Double, Double) =
        hp < 1 ? (c, x, 0) : hp < 2 ? (x, c, 0) : hp < 3 ? (0, c, x) : hp < 4 ? (0, x, c) : hp < 5 ? (x, 0, c) : (c, 0, x)
    return (r + m, g + m, b + m)
}
/// Tweetbot's gradient runs from (163, 224, 255) at the top to (58, 134, 255): hue 200°→217°,
/// saturation 36%→77%. Pull the hue toward Bluesky's 211°, push saturation up and take a
/// little brightness off the deeper end: roughly #3093FC → #1063EC, around Bluesky's #1185FE.
func blueShift(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
    let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
    guard mx > 0, d > 0 else { return (r, g, b) }
    let s = d / mx
    var h = mx == r ? 60 * ((g - b) / d) : mx == g ? 60 * ((b - r) / d + 2) : 60 * ((r - g) / d + 4)
    if h < 0 { h += 360 }
    let w = smoothstep(178, 195, h) * (1 - smoothstep(232, 250, h)) * smoothstep(0.10, 0.22, s)
    guard w > 0 else { return (r, g, b) }
    let deep = min(1, max(0, (s - 0.35) / 0.45))
    let (r2, g2, b2) = hsvToRgb(211 + (h - 208) * 0.35, 1 - (1 - s) * 0.3, mx * (0.99 - 0.07 * deep))
    return (r + (r2 - r) * w, g + (g2 - g) * w, b + (b2 - b) * w)
}
func recolorAppIcon(_ app: String) {
    let plistPath = "\(app)/Contents/Info.plist"
    guard let bundle = Bundle(path: app), let icon = bundle.image(forResource: "AppIcon") else {
        step("no AppIcon in \(app); leaving the icon alone"); return
    }
    let set = NSTemporaryDirectory() + "atbot-\(getpid()).iconset"
    try? fm.removeItem(atPath: set)
    try! fm.createDirectory(atPath: set, withIntermediateDirectories: true)
    let sizes: [(String, Int)] = [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                                  ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)]
    for (name, px) in sizes {
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { die("no bitmap context") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let p = ctx.data!.bindMemory(to: UInt8.self, capacity: px * px * 4)
        for i in stride(from: 0, to: px * px * 4, by: 4) {
            let a = Double(p[i + 3]) / 255
            if a == 0 { continue }
            let (r, g, b) = blueShift(Double(p[i]) / 255 / a, Double(p[i + 1]) / 255 / a, Double(p[i + 2]) / 255 / a)
            p[i] = UInt8(max(0, min(255, (r * a * 255).rounded())))
            p[i + 1] = UInt8(max(0, min(255, (g * a * 255).rounded())))
            p[i + 2] = UInt8(max(0, min(255, (b * a * 255).rounded())))
        }
        let url = URL(fileURLWithPath: "\(set)/icon_\(name).png") as CFURL
        guard let img = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil) else { die("couldn't render the icon") }
        CGImageDestinationAddImage(dest, img, nil)
        if !CGImageDestinationFinalize(dest) { die("couldn't write the icon") }
    }
    if run("/usr/bin/iconutil", ["-c", "icns", "-o", "\(app)/Contents/Resources/AppIcon.icns", set]) != 0 { die("iconutil failed") }
    try? fm.removeItem(atPath: set)
    if let plist = NSMutableDictionary(contentsOfFile: plistPath) {
        plist.removeObject(forKey: "CFBundleIconName")
        plist["CFBundleIconFile"] = "AppIcon"
        plist.write(toFile: plistPath, atomically: true)
    }
    step("gave atbot a Bluesky-blue icon")
}

// ---- pipeline ----------------------------------------------------------------
let out = (outPath as NSString).expandingTildeInPath
let C = "\(out)/Contents"

step("copy \(tweetbot) -> \(out)")
try? fm.removeItem(atPath: out)
try? fm.createDirectory(atPath: (out as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
if run("/usr/bin/ditto", [tweetbot, out]) != 0 { die("ditto failed") }

step("re-identify as '\(NEW_NAME)' (\(NEW_ID)) + '\(NEW_SCHEME)://' scheme")
try! fm.moveItem(atPath: "\(C)/MacOS/Tweetbot", toPath: "\(C)/MacOS/\(NEW_NAME)")
editInfoPlist("\(C)/Info.plist")
recolorAppIcon(out)

step("neutralize MAS receipt check + watchdog timers")
patchReceipt(URL(fileURLWithPath: "\(C)/MacOS/\(NEW_NAME)"))

step("install dylib + inject load command into PTHCommon")
try! fm.copyItem(atPath: dylibSrc, toPath: "\(C)/Frameworks/libtweetbot-atproto.dylib")
var pth = "\(C)/Frameworks/PTHCommon.framework/Versions/A/PTHCommon"
if !fm.fileExists(atPath: pth) { pth = "\(C)/Frameworks/PTHCommon.framework/PTHCommon" }
injectFramework(URL(fileURLWithPath: pth), installPath: INSTALL_PATH)

if let h = handle, let pw = appPassword {
    step("bake in Bluesky credentials")
    var creds: [String: String] = ["handle": h, "appPassword": pw]
    if let p = pds { creds["pds"] = p }
    let data = try! JSONSerialization.data(withJSONObject: creds, options: .prettyPrinted)
    try! data.write(to: URL(fileURLWithPath: "\(C)/Resources/atproto.json"))
}

step("re-sign ad-hoc (trimmed entitlements, inside-out)")
// trimmed entitlements inline (drops team-scoped keys that break ad-hoc launch)
let ent = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.network.client</key><true/>
  <key>com.apple.security.network.server</key><true/>
  <key>com.apple.security.files.user-selected.read-write</key><true/>
  <key>com.apple.security.files.downloads.read-write</key><true/>
</dict></plist>
"""
let entPath = NSTemporaryDirectory() + "atbot.entitlements"
try! ent.write(toFile: entPath, atomically: true, encoding: .utf8)
// codesign reports "replacing existing signature" for every bundle; keep its output for
// failures so the GUI's log stays readable.
func sign(_ p: String, entitlements: Bool) {
    var a = ["--force", "-s", "-"]
    if entitlements { a += ["--entitlements", entPath] }
    a.append(p)
    let proc = Process(); proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign"); proc.arguments = a
    let out = Pipe(); proc.standardOutput = out; proc.standardError = out
    do { try proc.run() } catch { die("failed to launch codesign: \(error)") }
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    proc.waitUntilExit()
    if proc.terminationStatus != 0 { print(text, terminator: ""); die("codesign failed for \((p as NSString).lastPathComponent)") }
}
sign("\(C)/Frameworks/libtweetbot-atproto.dylib", entitlements: false)
sign("\(C)/Frameworks/Model.framework", entitlements: false)
sign("\(C)/Frameworks/PTHCommon.framework", entitlements: false)
if let items = try? fm.contentsOfDirectory(atPath: "\(C)/PlugIns") {
    for it in items where it.hasSuffix(".appex") { sign("\(C)/PlugIns/\(it)", entitlements: true) }
}
sign("\(C)/MacOS/\(NEW_NAME)", entitlements: true)
sign(out, entitlements: true)

print("\n✓ atbot created at \(out)")
if handle == nil { print("  (no credentials baked in — add them in Resources/atproto.json or via Add Account)") }
print("  open it with:  open \(out)")
