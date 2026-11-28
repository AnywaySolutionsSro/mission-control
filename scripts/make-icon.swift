// Draws the Mission Control app icon and writes Resources/AppIcon.icns and
// Resources/AppIcon-Dev.icns (the same icon with a DEV ribbon, for scripts/dev.sh builds).
//
//   swift scripts/make-icon.swift                 regenerate both .icns files
//   swift scripts/make-icon.swift <preview-dir>   also keep the PNG iconsets there
//
// Every size is drawn natively (not downscaled), so the small sizes get thicker strokes
// and fewer details. The design: a radar reticle on a navy squircle, a constellation of
// blue session dots and one glowing amber dot, the session that is waiting on you.
import AppKit
import CoreGraphics
import Foundation

// MARK: - Palette

struct RGBA {
    let r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat
    init(_ hex: UInt32, _ alpha: CGFloat = 1) {
        r = CGFloat((hex >> 16) & 0xFF) / 255
        g = CGFloat((hex >> 8) & 0xFF) / 255
        b = CGFloat(hex & 0xFF) / 255
        a = alpha
    }
    func with(alpha: CGFloat) -> RGBA { RGBA(r: r, g: g, b: b, a: alpha) }
    private init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }
    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

enum Palette {
    static let navyTop = RGBA(0x22_3A_66)
    static let navyBottom = RGBA(0x07_0D_1E)
    static let glow = RGBA(0x2F_6B_D8)
    static let accent = RGBA(0x5A_A0_FF)
    static let accentBright = RGBA(0xA8_CF_FF)
    static let amber = RGBA(0xFF_B0_20)
    static let amberCore = RGBA(0xFF_E2_A0)
    static let devOrange = RGBA(0xFF_6A_13)
    static let devStripe = RGBA(0xC2_41_00)
}

// MARK: - Geometry (in a 1024-point design space)

let design: CGFloat = 1024
let bodyInset: CGFloat = 100  // Apple's grid: an 824-point body inside the 1024 canvas.
let body = CGRect(x: bodyInset, y: bodyInset, width: design - 2 * bodyInset, height: design - 2 * bodyInset)
let center = CGPoint(x: design / 2, y: design / 2)

/// A superellipse squircle close to the macOS icon shape.
func squircle(in rect: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + a * copysign(pow(abs(c), 2 / n), c)
        let y = rect.midY + b * copysign(pow(abs(s), 2 / n), s)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

/// Stroke widths never fall below about one output pixel.
struct Strokes {
    let px: CGFloat  // design points per output pixel
    func width(_ designWidth: CGFloat, minPixels: CGFloat = 1) -> CGFloat {
        max(designWidth, minPixels * px)
    }
}

// MARK: - Drawing

func drawBackground(_ ctx: CGContext, shape: CGPath) {
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let linear = CGGradient(colorsSpace: space,
                            colors: [Palette.navyTop.cg, Palette.navyBottom.cg] as CFArray,
                            locations: [0, 1])!
    ctx.drawLinearGradient(linear, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])
    // A blue undertone glowing out of the reticle's centre.
    let glow = CGGradient(colorsSpace: space,
                          colors: [Palette.glow.with(alpha: 0.55).cg, Palette.glow.with(alpha: 0).cg] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 400, options: [])
    ctx.restoreGState()
}

func drawSweep(_ ctx: CGContext, radius: CGFloat) {
    // A radar sweep: a wedge that fades out behind the beam, which points up and to the right.
    let beamAngle: CGFloat = .pi / 4
    let span: CGFloat = .pi * 0.55
    // Many thin wedges, brightening toward the beam (a hand-made conic gradient).
    let slices = 120
    for i in 0..<slices {
        let t0 = CGFloat(i) / CGFloat(slices), t1 = CGFloat(i + 1) / CGFloat(slices)
        let wedge = CGMutablePath()
        wedge.move(to: center)
        wedge.addArc(center: center, radius: radius,
                     startAngle: beamAngle - span * (1 - t0), endAngle: beamAngle - span * (1 - t1) + 0.002,
                     clockwise: false)
        wedge.closeSubpath()
        ctx.addPath(wedge)
        ctx.setFillColor(Palette.accent.with(alpha: 0.42 * pow(t1, 2.2)).cg)
        ctx.fillPath()
    }

    ctx.saveGState()
    ctx.setStrokeColor(Palette.accentBright.with(alpha: 0.9).cg)
    ctx.setLineWidth(6)
    ctx.setLineCap(.round)
    ctx.move(to: center)
    ctx.addLine(to: CGPoint(x: center.x + radius * cos(beamAngle), y: center.y + radius * sin(beamAngle)))
    ctx.strokePath()
    ctx.restoreGState()
}

func drawReticle(_ ctx: CGContext, strokes: Strokes, small: Bool) {
    let rings: [CGFloat] = small ? [320, 190] : [320, 230, 140]
    ctx.saveGState()
    ctx.setLineCap(.round)
    for (index, r) in rings.enumerated() {
        let alpha: CGFloat = index == 0 ? 0.85 : 0.45
        ctx.setStrokeColor(Palette.accent.with(alpha: alpha).cg)
        ctx.setLineWidth(strokes.width(index == 0 ? 14 : 8, minPixels: small ? 1.4 : 1))
        ctx.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
        ctx.strokePath()
    }
    // Crosshair: four arms with a gap around the centre, running just past the outer ring.
    ctx.setStrokeColor(Palette.accentBright.with(alpha: 0.9).cg)
    ctx.setLineWidth(strokes.width(12, minPixels: small ? 1.4 : 1))
    let inner: CGFloat = 60, outer: CGFloat = 372
    for angle in stride(from: CGFloat(0), to: 2 * .pi, by: .pi / 2) {
        ctx.move(to: CGPoint(x: center.x + inner * cos(angle), y: center.y + inner * sin(angle)))
        ctx.addLine(to: CGPoint(x: center.x + outer * cos(angle), y: center.y + outer * sin(angle)))
    }
    ctx.strokePath()
    if !small {
        // Bearing ticks on the outer ring.
        ctx.setStrokeColor(Palette.accent.with(alpha: 0.6).cg)
        ctx.setLineWidth(strokes.width(5))
        for i in 0..<24 where i % 6 != 0 {
            let angle = CGFloat(i) * .pi / 12
            let from: CGFloat = 320, to: CGFloat = i % 2 == 0 ? 296 : 306
            ctx.move(to: CGPoint(x: center.x + from * cos(angle), y: center.y + from * sin(angle)))
            ctx.addLine(to: CGPoint(x: center.x + to * cos(angle), y: center.y + to * sin(angle)))
        }
        ctx.strokePath()
    }
    ctx.restoreGState()
}

func dot(_ ctx: CGContext, at p: CGPoint, radius: CGFloat, color: RGBA) {
    ctx.setFillColor(color.cg)
    ctx.fillEllipse(in: CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius))
}

func glowDot(_ ctx: CGContext, at p: CGPoint, radius: CGFloat, halo: CGFloat, color: RGBA, core: RGBA) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(colorsSpace: space,
                              colors: [color.with(alpha: 0.75).cg, color.with(alpha: 0).cg] as CFArray,
                              locations: [0, 1])!
    ctx.drawRadialGradient(gradient, startCenter: p, startRadius: radius * 0.6, endCenter: p, endRadius: halo, options: [])
    dot(ctx, at: p, radius: radius, color: color)
    dot(ctx, at: p, radius: radius * 0.5, color: core)
}

func polar(_ r: CGFloat, _ degrees: CGFloat) -> CGPoint {
    let t = degrees * .pi / 180
    return CGPoint(x: center.x + r * cos(t), y: center.y + r * sin(t))
}

func drawSessions(_ ctx: CGContext, strokes: Strokes, small: Bool) {
    // The constellation: sessions working away in blue.
    let blue: [(CGFloat, CGFloat, CGFloat)] = small
        ? [(230, 150, 30), (190, 290, 30)]
        : [(230, 150, 24), (140, 215, 18), (290, 250, 20), (190, 300, 22), (270, 100, 16)]
    for (r, deg, size) in blue {
        let p = polar(r, deg)
        glowDot(ctx, at: p, radius: max(size, 1.2 * strokes.px), halo: size * 2.6,
                color: Palette.accent, core: Palette.accentBright)
    }
    // The one that needs you: amber, bright, in the sweep.
    glowDot(ctx, at: polar(230, 32), radius: small ? 52 : 40, halo: small ? 120 : 140,
            color: Palette.amber, core: Palette.amberCore)
    // Centre pip.
    dot(ctx, at: center, radius: max(16, 1.2 * strokes.px), color: Palette.accentBright)
}

func drawBevel(_ ctx: CGContext, shape: CGPath, strokes: Strokes) {
    // A thin light rim along the top and a dark one at the bottom give the slab some depth.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    ctx.addPath(shape)
    ctx.setLineWidth(strokes.width(10))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let rim = CGGradient(colorsSpace: space,
                         colors: [RGBA(0xFFFFFF, 0.35).cg, RGBA(0xFFFFFF, 0.04).cg, RGBA(0x000000, 0.35).cg] as CFArray,
                         locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(rim, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])
    ctx.restoreGState()
}

func drawDevRibbon(_ ctx: CGContext, shape: CGPath, small: Bool) {
    // A striped orange band across the bottom-right corner, reading "DEV".
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let bandCenter = CGPoint(x: body.maxX - 170, y: body.minY + 170)
    let bandWidth: CGFloat = small ? 230 : 190
    ctx.translateBy(x: bandCenter.x, y: bandCenter.y)
    ctx.rotate(by: .pi / 4)
    let band = CGRect(x: -700, y: -bandWidth / 2, width: 1400, height: bandWidth)
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 24, color: RGBA(0x000000, 0.5).cg)
    ctx.setFillColor(Palette.devOrange.cg)
    ctx.fill(band)
    ctx.setShadow(offset: .zero, blur: 0, color: nil)
    if !small {
        ctx.saveGState()
        ctx.clip(to: band)
        ctx.setFillColor(Palette.devStripe.with(alpha: 0.55).cg)
        var x: CGFloat = -700
        while x < 700 {
            let stripe = CGMutablePath()
            stripe.move(to: CGPoint(x: x, y: band.minY))
            stripe.addLine(to: CGPoint(x: x + 40, y: band.minY))
            stripe.addLine(to: CGPoint(x: x + 40 + bandWidth, y: band.maxY))
            stripe.addLine(to: CGPoint(x: x + bandWidth, y: band.maxY))
            stripe.closeSubpath()
            ctx.addPath(stripe)
            x += 100
        }
        ctx.fillPath()
        // Hairlines along both edges.
        ctx.setFillColor(RGBA(0xFFFFFF, 0.55).cg)
        ctx.fill(CGRect(x: band.minX, y: band.maxY - 8, width: band.width, height: 8))
        ctx.fill(CGRect(x: band.minX, y: band.minY, width: band.width, height: 8))
        ctx.restoreGState()
    }
    drawRibbonText(ctx, height: bandWidth * 0.62)
    ctx.restoreGState()
}

func drawRibbonText(_ ctx: CGContext, height: CGFloat) {
    let font = NSFont.systemFont(ofSize: height, weight: .black)
    let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white,
        .kern: height * 0.08,
    ]
    let text = NSAttributedString(string: "DEV", attributes: attributes)
    let line = CTLineCreateWithAttributedString(text)
    let bounds = CTLineGetImageBounds(line, ctx)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 6, color: RGBA(0x5A_1E_00, 0.8).cg)
    ctx.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

func render(pixels: Int, dev: Bool) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    let scale = CGFloat(pixels) / design
    ctx.scaleBy(x: scale, y: scale)
    let strokes = Strokes(px: 1 / scale)
    let small = pixels <= 64

    let shape = squircle(in: body)
    // The drop shadow under the slab, as macOS icons have.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: RGBA(0x000000, 0.45).cg)
    ctx.addPath(shape)
    ctx.setFillColor(Palette.navyBottom.cg)
    ctx.fillPath()
    ctx.restoreGState()

    drawBackground(ctx, shape: shape)
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    drawSweep(ctx, radius: 320)
    drawReticle(ctx, strokes: strokes, small: small)
    drawSessions(ctx, strokes: strokes, small: small)
    ctx.restoreGState()
    if dev { drawDevRibbon(ctx, shape: shape, small: small) }
    drawBevel(ctx, shape: shape, strokes: strokes)
    return ctx.makeImage()!
}

// MARK: - Output

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw IconError("cannot create \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw IconError("cannot write \(url.path)") }
}

struct IconError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func makeIconset(at directory: URL, dev: Bool) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for points in [16, 32, 128, 256, 512] {
        for factor in [1, 2] {
            let suffix = factor == 1 ? "" : "@2x"
            let url = directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
            try writePNG(render(pixels: points * factor, dev: dev), to: url)
        }
    }
}

func iconutil(_ iconset: URL, to icns: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw IconError("iconutil failed for \(iconset.path)") }
}

func main() throws {
    let arguments = CommandLine.arguments.dropFirst()
    guard arguments.count <= 1 else { throw IconError("usage: swift scripts/make-icon.swift [preview-dir]") }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let resources = root.appendingPathComponent("Resources")
    let work = arguments.first.map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.temporaryDirectory.appendingPathComponent("mc-icon-\(getpid())")
    defer { if arguments.isEmpty { try? FileManager.default.removeItem(at: work) } }

    for (name, dev) in [("AppIcon", false), ("AppIcon-Dev", true)] {
        let iconset = work.appendingPathComponent("\(name).iconset")
        try? FileManager.default.removeItem(at: iconset)
        try makeIconset(at: iconset, dev: dev)
        try iconutil(iconset, to: resources.appendingPathComponent("\(name).icns"))
        print("make-icon: wrote Resources/\(name).icns")
    }
}

do {
    try main()
} catch {
    FileHandle.standardError.write(Data("make-icon: \(error)\n".utf8))
    exit(1)
}
