// Draws the app icon (orange ✳-style spark on a cream rounded square) → AppIcon.icns.
// Run: swift icon.swift   (build.sh does this only when AppIcon.icns is missing)
import AppKit

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // macOS icon grid: art inset ~10%, corner radius ~22.5% of the tile
    let inset = s * 0.1, tile = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    ctx.addPath(CGPath(roundedRect: tile, cornerWidth: tile.width * 0.225, cornerHeight: tile.width * 0.225, transform: nil))
    ctx.setFillColor(CGColor(srgbRed: 0.98, green: 0.96, blue: 0.93, alpha: 1))
    ctx.fillPath()

    ctx.translateBy(x: s / 2, y: s / 2)
    ctx.setFillColor(CGColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1))  // #D97757
    let r = tile.width * 0.36
    let lengths: [CGFloat] = [1, 0.82, 0.95, 0.78, 1, 0.86, 0.93, 0.8, 0.98, 0.84, 0.9, 0.79]  // organic, uneven spark
    for (i, len) in lengths.enumerated() {
        let L = r * len, base = r * 0.3, tip = r * 0.11
        let ray = CGMutablePath()
        ray.move(to: CGPoint(x: -base / 2, y: 0))
        ray.addLine(to: CGPoint(x: -tip / 2, y: L))
        ray.addArc(center: CGPoint(x: 0, y: L), radius: tip / 2, startAngle: .pi, endAngle: 0, clockwise: true)
        ray.addLine(to: CGPoint(x: base / 2, y: 0))
        ray.closeSubpath()
        var t = CGAffineTransform(rotationAngle: CGFloat(i) * .pi * 2 / CGFloat(lengths.count) + 0.13)
        ctx.addPath(ray.copy(using: &t)!)
    }
    ctx.addEllipse(in: CGRect(x: -r * 0.22, y: -r * 0.22, width: r * 0.44, height: r * 0.44))
    ctx.fillPath()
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
