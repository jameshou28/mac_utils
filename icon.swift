// Draws the app icon (a black MacBook notch with a live activity, on a navy screen) → AppIcon.icns.
// Run: swift icon.swift   (build.sh does this only when AppIcon.icns is missing)
import AppKit

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    func rgb(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
    }
    // macOS icon grid: art inset ~10%, corner radius ~22.5% of the tile
    let inset = s * 0.1, t = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    ctx.addPath(CGPath(roundedRect: t, cornerWidth: t.width * 0.225, cornerHeight: t.width * 0.225, transform: nil))
    ctx.clip()
    ctx.setFillColor(rgb(0x1B2A4A)); ctx.fill(t)  // navy "screen"
    // black bezel across the top, with the notch hanging from it
    let ink = rgb(0x050505), bez = t.width * 0.07, w = t.width * 0.58, h = t.width * 0.19
    ctx.setFillColor(ink); ctx.fill(CGRect(x: t.minX, y: t.maxY - bez, width: t.width, height: bez))
    let n = CGRect(x: t.midX - w / 2, y: t.maxY - bez - h, width: w, height: h + 1)
    let notch = CGMutablePath()
    notch.move(to: CGPoint(x: n.minX, y: n.maxY)); notch.addLine(to: CGPoint(x: n.maxX, y: n.maxY))
    notch.addArc(tangent1End: CGPoint(x: n.maxX, y: n.minY), tangent2End: CGPoint(x: n.minX, y: n.minY), radius: h * 0.5)
    notch.addArc(tangent1End: CGPoint(x: n.minX, y: n.minY), tangent2End: CGPoint(x: n.minX, y: n.maxY), radius: h * 0.5)
    notch.closeSubpath()
    ctx.addPath(notch); ctx.fillPath()
    // live activity inside the notch: music bars + green status dot
    let cy = n.midY - h * 0.05
    ctx.setFillColor(rgb(0xFFFFFF, 0.92))
    for (i, f) in [0.3, 0.55, 0.38, 0.6].enumerated() {
        let bh = h * f
        ctx.addPath(CGPath(roundedRect: CGRect(x: n.minX + h * 0.5 + CGFloat(i) * h * 0.21, y: cy - bh / 2, width: h * 0.11, height: bh),
                           cornerWidth: h * 0.055, cornerHeight: h * 0.055, transform: nil))
    }
    ctx.fillPath()
    ctx.setFillColor(rgb(0x4ADE80)); ctx.fillEllipse(in: CGRect(x: n.maxX - h * 0.68, y: cy - h * 0.18, width: h * 0.36, height: h * 0.36))
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

let set = URL(fileURLWithPath: "AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    try! render(pt).write(to: set.appendingPathComponent("icon_\(pt)x\(pt).png"))
    try! render(pt * 2).write(to: set.appendingPathComponent("icon_\(pt)x\(pt)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "AppIcon.icns"]
try! p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
print(p.terminationStatus == 0 ? "wrote AppIcon.icns" : "iconutil failed")
