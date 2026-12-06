// Generates OwO Macros's vector .icns iconset and .dmg background using OwO Line design tokens.
// Usage: swift src/icon.swift <out-dir>
import AppKit

// Brand Kit palette
let anodizedBlack = CGColor(srgbRed: 16.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0, alpha: 1) // #101113
let satinBrass = CGColor(srgbRed: 200.0 / 255.0, green: 168.0 / 255.0, blue: 107.0 / 255.0, alpha: 1) // #C8A86B
let keycapGray = CGColor(srgbRed: 148.0 / 255.0, green: 148.0 / 255.0, blue: 148.0 / 255.0, alpha: 1) // #949494
let keycapSkirt = CGColor(srgbRed: 94.0 / 255.0, green: 94.0 / 255.0, blue: 94.0 / 255.0, alpha: 1) // #5E5E5E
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

// Geometry on Apple's 1024x1024 grid (y up from center).
// mouth == 0 selects crisp pixel-grid rendering for small icon sizes (16px and 32px).
struct FaceSpec {
    let r: CGFloat
    let y: CGFloat
    let eyeX: CGFloat
    let eyeY: CGFloat
    let eyeRX: CGFloat
    let eyeRY: CGFloat
    let mouthX: CGFloat
    let mouth: CGFloat
    let mouthY: CGFloat
    let line: CGFloat
}

struct KeysSpec {
    let w: CGFloat
    let h: CGFloat
    let gap: CGFloat
    let top: CGFloat
    let round: CGFloat
    let rim: CGFloat
    let lip: CGFloat
}

struct LookSpec {
    let face: FaceSpec
    let keys: KeysSpec?
    let brassHeight: CGFloat
}

let big = LookSpec(
    face: FaceSpec(r: 224, y: 88, eyeX: 94, eyeY: 22, eyeRX: 34, eyeRY: 40, mouthX: 20, mouth: 22, mouthY: -44, line: 24),
    keys: KeysSpec(w: 128, h: 96, gap: 32, top: -180, round: 28, rim: 16, lip: 24),
    brassHeight: 26
)
let px32: CGFloat = 32
let small = LookSpec(
    face: FaceSpec(
        r: 8.5 * px32, y: 2.8 * px32, eyeX: 3.8 * px32, eyeY: 1.0 * px32,
        eyeRX: 1.5 * px32, eyeRY: 1.8 * px32, mouthX: 0, mouth: 0, mouthY: -2.8 * px32, line: px32
    ),
    keys: KeysSpec(w: 4 * px32, h: 3 * px32, gap: 2 * px32, top: -7.5 * px32, round: px32, rim: 0, lip: px32),
    brassHeight: px32
)
let tiny = LookSpec(
    face: FaceSpec(r: 352, y: 24, eyeX: 152, eyeY: 88, eyeRX: 64, eyeRY: 80, mouthX: 0, mouth: 0, mouthY: -104, line: 64),
    keys: nil,
    brassHeight: 64
)

// macOS icon squircle (824/1024 superellipse, n = 5).
func squircle(_ half: CGFloat, n: CGFloat = 5) -> CGPath {
    let p = CGMutablePath()
    for i in 0..<360 {
        let t = CGFloat(i) * .pi / 180, c = cos(t), s = sin(t)
        let pt = CGPoint(x: half * copysign(pow(abs(c), 2 / n), c), y: half * copysign(pow(abs(s), 2 / n), s))
        i == 0 ? p.move(to: pt) : p.addLine(to: pt)
    }
    p.closeSubpath()
    return p
}

// OwO face path: two open round O eyes and a clean w mouth.
func owoPath(_ f: FaceSpec) -> CGPath {
    let p = CGMutablePath()
    for side: CGFloat in [-1, 1] {
        let cx = side * f.eyeX
        let cy = f.y + f.eyeY
        p.addEllipse(in: CGRect(x: cx - f.eyeRX, y: cy - f.eyeRY, width: 2 * f.eyeRX, height: 2 * f.eyeRY))
    }
    guard f.mouth > 0 else { return p }
    let x = f.mouthX, m = f.mouth, y = f.y + f.mouthY, a = acos(min(x / m, 1))
    p.move(to: CGPoint(x: -x - m, y: y))
    p.addArc(center: CGPoint(x: -x, y: y), radius: m, startAngle: .pi, endAngle: -a, clockwise: false)
    p.addArc(center: CGPoint(x: x, y: y), radius: m, startAngle: .pi + a, endAngle: 0, clockwise: false)
    return p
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

func render(_ s: Int) throws -> Data {
    let ctx = try makeContext(width: s, height: s)
    let k = CGFloat(s) / 1024
    let look: LookSpec = s <= 16 ? tiny : (s <= 32 ? small : big)
    let f = look.face
    let keys = look.keys
    let brassHeight = look.brassHeight
    ctx.scaleBy(x: k, y: k)
    ctx.translateBy(x: 512, y: 512)

    let bodyHalf: CGFloat = s > 32 ? 412 : (412 * k).rounded(.up) / k
    let bodyPath = squircle(bodyHalf)

    // Anodized Black squircle body with standard macOS drop shadow on larger sizes.
    ctx.saveGState()
    if s > 32 {
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 20 * k, color: CGColor(gray: 0, alpha: 0.32))
    }
    ctx.addPath(bodyPath)
    ctx.setFillColor(anodizedBlack)
    ctx.fillPath()
    ctx.restoreGState()

    // Satin Brass bottom hairline skirt clipped cleanly to the squircle interior.
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    ctx.setFillColor(satinBrass)
    ctx.fill(CGRect(x: -bodyHalf, y: -bodyHalf, width: bodyHalf * 2, height: brassHeight))
    ctx.restoreGState()

    // Keycap Gray face circle.
    ctx.setFillColor(keycapGray)
    ctx.fillEllipse(in: CGRect(x: -f.r, y: f.y - f.r, width: 2 * f.r, height: 2 * f.r))

    // Three 3D XDA keycaps (#949494 top, #5E5E5E skirt).
    if let b = keys {
        let stride = b.w + b.gap
        let keyY = b.top - b.h
        let capW = b.w - 2 * b.rim
        let capH = b.h - b.lip - b.rim / 2
        let capRound = max(0, b.round - b.rim)
        for i in -1...1 {
            let keyX = CGFloat(i) * stride - b.w / 2
            let key = CGRect(x: keyX, y: keyY, width: b.w, height: b.h)
            let cap = CGRect(x: keyX + b.rim, y: keyY + b.lip, width: capW, height: capH)
            if b.lip > 0 {
                ctx.setFillColor(keycapSkirt)
                ctx.addPath(CGPath(roundedRect: key, cornerWidth: b.round, cornerHeight: b.round, transform: nil))
                ctx.fillPath()
            }
            ctx.setFillColor(keycapGray)
            ctx.addPath(CGPath(roundedRect: cap, cornerWidth: capRound, cornerHeight: capRound, transform: nil))
            ctx.fillPath()
        }
    }

    // OwO features in Anodized Black.
    ctx.addPath(owoPath(f))
    ctx.setStrokeColor(anodizedBlack)
    ctx.setLineWidth(f.line)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    if f.mouth == 0 {
        // Pixel-aligned w mouth at 16px and 32px so small sizes stay razor sharp.
        ctx.setFillColor(anodizedBlack)
        for (x, y) in [(-3, 0), (-1, 0), (0, 0), (2, 0), (-2, -1), (1, -1)] as [(CGFloat, CGFloat)] {
            ctx.fill(CGRect(x: x * f.line, y: f.y + f.mouthY + (y - 0.5) * f.line, width: f.line, height: f.line))
        }
    }

    guard let cgImage = ctx.makeImage(),
          let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
        throw IconError.imageEncodingFailed
    }
    return png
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
    let iconset = outDir.appendingPathComponent("AppIcon.iconset")
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
    for pt in [16, 32, 128, 256, 512] {
        try render(pt).write(to: iconset.appendingPathComponent("icon_\(pt)x\(pt).png"))
        try render(pt * 2).write(to: iconset.appendingPathComponent("icon_\(pt)x\(pt)@2x.png"))
    }
    try background(1).write(to: outDir.appendingPathComponent("background.png"))
    try background(2).write(to: outDir.appendingPathComponent("background@2x.png"))
    print("wrote \(iconset.path)")
} catch {
    fputs("owo-macros icon error: \(error)\n", stderr)
    exit(1)
}
