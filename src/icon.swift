// Generates OwO Macros's .dmg background using OwO Line design tokens.
// Usage: swift src/icon.swift <out-dir>
import AppKit

// Brand Kit palette
let anodizedBlack = CGColor(srgbRed: 16.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0, alpha: 1) // #101113
let satinBrass = CGColor(srgbRed: 200.0 / 255.0, green: 168.0 / 255.0, blue: 107.0 / 255.0, alpha: 1) // #C8A86B
let warmInk = CGColor(srgbRed: 236.0 / 255.0, green: 234.0 / 255.0, blue: 228.0 / 255.0, alpha: 1) // #ECEAE4
let mutedInk = CGColor(srgbRed: 140.0 / 255.0, green: 143.0 / 255.0, blue: 150.0 / 255.0, alpha: 1) // #8C8F96

enum IconError: Error, CustomStringConvertible {
    case colorSpaceUnavailable
    case contextCreationFailed(Int, Int)
    case imageEncodingFailed

    var description: String {
        switch self {
        case .colorSpaceUnavailable: return "failed to allocate sRGB color space"
        case .contextCreationFailed(let w, let h): return "failed to create \(w)x\(h) CGContext"
        case .imageEncodingFailed: return "failed to encode PNG image"
        }
    }
}

func makeContext(width: Int, height: Int) throws -> CGContext {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else {
        throw IconError.colorSpaceUnavailable
    }
    guard let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw IconError.contextCreationFailed(width, height)
    }
    return ctx
}

// 640x400 DMG window background in #101113 with Satin Brass (#C8A86B) arc + chevron.
func background(_ scale: CGFloat) throws -> Data {
    let size = CGSize(width: 640, height: 400)
    let ctx = try makeContext(width: Int(size.width * scale), height: Int(size.height * scale))
    ctx.setFillColor(anodizedBlack)
    ctx.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
    ctx.translateBy(x: 0, y: size.height * scale)
    ctx.scaleBy(x: scale, y: -scale)

    // Subtle Satin Brass bottom accent hairline across the DMG canvas.
    ctx.setFillColor(satinBrass)
    ctx.fill(CGRect(x: 0, y: size.height - 3, width: size.width, height: 3))

    // Satin Brass hop arc and chevron from OwO Macros.app (160, 185) to Applications (480, 185).
    let from = CGPoint(x: 238, y: 182), to = CGPoint(x: 402, y: 182), top = CGPoint(x: 320, y: 142)
    ctx.move(to: from)
    ctx.addQuadCurve(to: to, control: top)
    let angle = atan2(to.y - top.y, to.x - top.x)
    for turn: CGFloat in [-0.6, 0.6] {
        ctx.move(to: to)
        ctx.addLine(to: CGPoint(x: to.x - 11 * cos(angle + turn), y: to.y - 11 * sin(angle + turn)))
    }
    ctx.setStrokeColor(satinBrass)
    ctx.setLineWidth(2.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    func say(_ text: String, _ y: CGFloat, _ pt: CGFloat, _ weight: NSFont.Weight, _ color: CGColor) {
        let plain = NSFont.systemFont(ofSize: pt, weight: weight)
        let font = NSFont(descriptor: plain.fontDescriptor.withDesign(.rounded) ?? plain.fontDescriptor, size: pt) ?? plain
        let nsColor = NSColor(cgColor: color) ?? NSColor.lightGray
        let line = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: nsColor])
        line.draw(at: CGPoint(x: 320 - line.size().width / 2, y: y))
    }
    say("talk. hop. confirm.", 44, 13, .semibold, satinBrass)
    say("drag OwO Macros into Applications - then open it from there", 300, 15, .medium, warmInk)
    say("blocked the first time? System Settings > Privacy & Security > Open Anyway", 330, 11, .regular, mutedInk)

    guard let cgImage = ctx.makeImage() else {
        throw IconError.imageEncodingFailed
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: size.width, height: size.height)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw IconError.imageEncodingFailed
    }
    return png
}

do {
    let args = CommandLine.arguments
    guard args.count > 1 else {
        fputs("usage: swift src/icon.swift <out-dir>\n", stderr)
        exit(1)
    }
    let outDir = URL(fileURLWithPath: args[1])
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try background(1).write(to: outDir.appendingPathComponent("background.png"))
    try background(2).write(to: outDir.appendingPathComponent("background@2x.png"))
    print("wrote DMG backgrounds to \(outDir.path)")
} catch {
    fputs("owo-macros icon error: \(error)\n", stderr)
    exit(1)
}
