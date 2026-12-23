// Zeichnet das App-Icon. Aufruf: swift icon/make-icon.swift && iconutil -c icns icon/AppIcon.iconset -o icon/AppIcon.icns
import AppKit

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255, CGFloat(hex & 255) / 255, a])!
}

/// Everything is drawn on a 1024 pt canvas (origin bottom left) and scaled.
func draw(_ c: CGContext) {
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186).cgPath
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0, 0.35))
    c.addPath(shape); c.setFillColor(color(0x2A1E5C)); c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(shape); c.clip()
    let g = CGGradient(colorsSpace: rgb, colors: [color(0x3B2A8C), color(0xB0438F), color(0xFF9A5A)] as CFArray, locations: [0, 0.55, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: 400, y: 924), end: CGPoint(x: 624, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // The notch, open: hangs from the top edge with flared shoulders.
    let l: CGFloat = 286, r: CGFloat = 738, top: CGFloat = 924, bottom: CGFloat = 560, f: CGFloat = 44, k: CGFloat = 120
    let p = CGMutablePath()
    p.move(to: CGPoint(x: l - f, y: top))
    p.addArc(tangent1End: CGPoint(x: l, y: top), tangent2End: CGPoint(x: l, y: top - f), radius: f)
    p.addArc(tangent1End: CGPoint(x: l, y: bottom), tangent2End: CGPoint(x: l + k, y: bottom), radius: k)
    p.addArc(tangent1End: CGPoint(x: r, y: bottom), tangent2End: CGPoint(x: r, y: bottom + k), radius: k)
    p.addArc(tangent1End: CGPoint(x: r, y: top), tangent2End: CGPoint(x: r + f, y: top), radius: f)
    p.closeSubpath()
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -16), blur: 50, color: color(0x1A0B33, 0.55))
    c.addPath(p); c.setFillColor(color(0x000000)); c.fillPath()
    c.restoreGState()

    // Equalizer bars
    c.setFillColor(color(0xFFFFFF))
    for (i, h) in [90, 160, 210, 130, 70].enumerated() {
        let w: CGFloat = 40, x = 512 + CGFloat(i - 2) * 68 - w / 2
        c.addPath(CGPath(roundedRect: CGRect(x: x, y: 738 - CGFloat(h) / 2, width: w, height: CGFloat(h)), cornerWidth: 20, cornerHeight: 20, transform: nil))
    }
    c.fillPath()
    c.restoreGState()
}

let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = pt * scale
        let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
        draw(c)
        let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        try png.write(to: out.appendingPathComponent("icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
    }
}
