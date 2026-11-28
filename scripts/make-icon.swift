// Renders the AI Mission Control app icon from its SVG sources and writes Resources/AppIcon.icns
// and Resources/AppIcon-Dev.icns (the same icon with a DEV ribbon, for scripts/dev.sh builds).
//
//   swift scripts/make-icon.swift                        regenerate both .icns files
//   swift scripts/make-icon.swift --keep <dir>           also keep the PNG iconsets in <dir>
//   swift scripts/make-icon.swift --preview <file.png>   compare every variation at 1024 and 32 px
//
// The artwork lives in docs/design/app-icon/: octopus-<variation>.svg for 128 px and up, and a
// simplified octopus-<variation>-small.svg (thicker strokes, fewer tentacles) for 16 to 64 px.
// SVGs are rasterised by AppKit (NSImage reads SVG), so only macOS tools are needed.
// To switch variations, change `defaultVariation` and rerun.
import AppKit
import CoreGraphics
import Foundation

let defaultVariation = "a"
let variations = ["a", "b", "c"]
let smallLimit = 64  // pixel sizes at or below this use the simplified artwork

struct IconError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Palette and geometry (in the 1024-point design space)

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
    static let devOrange = RGBA(0xFF_6A_13)
    static let devStripe = RGBA(0xC2_41_00)
}

let design: CGFloat = 1024
let body = CGRect(x: 100, y: 100, width: 824, height: 824)  // Apple's grid: an 824-point plate
let plate = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

// MARK: - Rendering

struct Artwork {
    let large: NSImage
    let small: NSImage

    init(variation: String, directory: URL) throws {
        func load(_ name: String) throws -> NSImage {
            let url = directory.appendingPathComponent(name)
            guard let image = NSImage(contentsOf: url) else { throw IconError("cannot read \(url.path)") }
            return image
        }
        large = try load("octopus-\(variation).svg")
        small = try load("octopus-\(variation)-small.svg")
    }

    func image(forPixels pixels: Int) -> NSImage { pixels <= smallLimit ? small : large }
}

func render(_ artwork: Artwork, pixels: Int, dev: Bool) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    let scale = CGFloat(pixels) / design
    ctx.scaleBy(x: scale, y: scale)
    let small = pixels <= smallLimit

    // A soft, flat drop shadow under the plate, as macOS icons have (none at small sizes).
    if !small {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: RGBA(0x000000, 0.35).cg)
        ctx.addPath(plate)
        ctx.setFillColor(RGBA(0x121519).cg)
        ctx.fillPath()
        ctx.restoreGState()
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    artwork.image(forPixels: pixels).draw(in: NSRect(x: 0, y: 0, width: design, height: design))
    NSGraphicsContext.restoreGraphicsState()

    if dev { drawDevRibbon(ctx, shape: plate, small: small) }
    return ctx.makeImage()!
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
    ctx.setFillColor(Palette.devOrange.cg)
    ctx.fill(band)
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
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "DEV", attributes: attributes))
    let bounds = CTLineGetImageBounds(line, ctx)
    ctx.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
    CTLineDraw(line, ctx)
}

// MARK: - Output

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw IconError("cannot create \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw IconError("cannot write \(url.path)") }
}

func makeIconset(_ artwork: Artwork, at directory: URL, dev: Bool) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for points in [16, 32, 128, 256, 512] {
        for factor in [1, 2] {
            let suffix = factor == 1 ? "" : "@2x"
            let url = directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
            try writePNG(render(artwork, pixels: points * factor, dev: dev), to: url)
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

/// One sheet with every variation: a 1024 px render on top, and below it the 32 px render at
/// actual size and magnified 8x (nearest neighbour) to judge small-size legibility.
func makePreview(directory: URL, to url: URL) throws {
    let cell = 1024, gap = 48, small = 32, zoom = 8
    let width = variations.count * cell + (variations.count + 1) * gap
    let height = cell + small * zoom + 3 * gap
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(RGBA(0x2A2D33).cg)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for (index, variation) in variations.enumerated() {
        let artwork = try Artwork(variation: variation, directory: directory)
        let x = gap + index * (cell + gap)
        ctx.draw(render(artwork, pixels: cell, dev: false),
                 in: CGRect(x: x, y: height - gap - cell, width: cell, height: cell))
        let tiny = render(artwork, pixels: small, dev: false)
        ctx.draw(tiny, in: CGRect(x: x, y: gap, width: small, height: small))
        ctx.interpolationQuality = .none
        ctx.draw(tiny, in: CGRect(x: x + small + gap, y: gap, width: small * zoom, height: small * zoom))
        ctx.interpolationQuality = .high
    }
    try writePNG(ctx.makeImage()!, to: url)
}

func main() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let sources = root.appendingPathComponent("docs/design/app-icon")
    if arguments.count == 2, arguments[0] == "--preview" {
        try makePreview(directory: sources, to: URL(fileURLWithPath: arguments[1]))
        print("make-icon: wrote \(arguments[1])")
        return
    }
    let keep = arguments.count == 2 && arguments[0] == "--keep"
    guard arguments.isEmpty || keep else {
        throw IconError("usage: swift scripts/make-icon.swift [--keep <dir> | --preview <file.png>]")
    }
    let work = keep ? URL(fileURLWithPath: arguments[1])
        : FileManager.default.temporaryDirectory.appendingPathComponent("mc-icon-\(getpid())")
    defer { if !keep { try? FileManager.default.removeItem(at: work) } }

    let artwork = try Artwork(variation: defaultVariation, directory: sources)
    let resources = root.appendingPathComponent("Resources")
    for (name, dev) in [("AppIcon", false), ("AppIcon-Dev", true)] {
        let iconset = work.appendingPathComponent("\(name).iconset")
        try? FileManager.default.removeItem(at: iconset)
        try makeIconset(artwork, at: iconset, dev: dev)
        try iconutil(iconset, to: resources.appendingPathComponent("\(name).icns"))
        print("make-icon: wrote Resources/\(name).icns (variation \(defaultVariation))")
    }
}

do {
    try main()
} catch {
    FileHandle.standardError.write(Data("make-icon: \(error)\n".utf8))
    exit(1)
}
