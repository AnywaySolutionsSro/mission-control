import AppKit
import CryptoKit
import Foundation
import ImageIO
import MCProtocol

/// Why an image was not accepted as a logo.
public enum LogoError: Error, Equatable, Sendable {
    case empty
    /// The source is over `ProjectLogoLimits.maxSourceBytes`, or its PNG over the caller's bound.
    case tooLarge
    /// Not a PNG, JPEG, ICNS or SVG (told by its bytes, never by its name).
    case notAnImage
    /// An SVG that refers outside itself, or carries scripts, entities or embedded documents.
    case unsafeSVG
    /// The right kind of file, but it does not decode, or its pixels are out of bounds.
    case undecodable

    public var message: String {
        switch self {
        case .empty: "the file is empty"
        case .tooLarge: "the image is too large (1 MB at most)"
        case .notAnImage: "not a PNG, JPEG, ICNS or SVG image"
        case .unsafeSVG: "the SVG refers to other files or carries scripts"
        case .undecodable: "the image cannot be read"
        }
    }
}

/// A logo as it is stored and sent: a PNG and the SHA-256 that names it.
public struct RasterizedLogo: Equatable, Sendable {
    public let png: Data
    /// Lower-case hex SHA-256 of `png`.
    public let hash: String
    public let width: Int
    public let height: Int
}

/// Turns an untrusted image file into a small PNG, or refuses it.
///
/// Only PNG, JPEG, ICNS and SVG are read, told apart by their leading bytes. Bitmaps are
/// decoded by ImageIO straight to a thumbnail, so a huge picture is never held in full; an
/// SVG is drawn only after `isSafe` found nothing that reaches outside the file. The result
/// is redrawn into a plain sRGB bitmap and re-encoded: no metadata, colour profile or
/// trailing bytes of the source survive.
public enum LogoRasterizer {
    /// A source wider or taller than this is refused, whatever its file size.
    static let maxSourcePixels = 8_192

    enum Kind: Equatable {
        case png, jpeg, icns, svg
    }

    /// What ImageIO must call each bitmap kind for it to be decoded.
    static let bitmapTypes: [Kind: String] = [.png: "public.png", .jpeg: "public.jpeg", .icns: "com.apple.icns"]

    public static func rasterize(
        _ source: Data, maxPixels: Int = ProjectLogoLimits.maxPixels, maxBytes: Int = ProjectLogoLimits.maxPNGBytes
    ) -> Result<RasterizedLogo, LogoError> {
        guard !source.isEmpty else { return .failure(.empty) }
        guard source.count <= ProjectLogoLimits.maxSourceBytes else { return .failure(.tooLarge) }
        guard let kind = kind(of: source) else { return .failure(.notAnImage) }
        let drawn: CGImage?
        if kind == .svg {
            guard isSafe(svg: source) else { return .failure(.unsafeSVG) }
            drawn = draw(svg: source, maxPixels: maxPixels)
        } else {
            drawn = bitmapTypes[kind].flatMap { thumbnail(of: source, type: $0, maxPixels: maxPixels) }
        }
        guard let drawn else { return .failure(.undecodable) }
        let png = png(of: normalized(drawn))
        guard png.count <= maxBytes else { return .failure(.tooLarge) }
        return .success(RasterizedLogo(png: png, hash: hash(of: png), width: drawn.width, height: drawn.height))
    }

    /// A stored logo or thumbnail, checked before it is shown: a PNG of at most `maxBytes`
    /// that decodes, scaled down to `maxPixels` if it is larger. Nil for anything else.
    public static func decodeStored(_ png: Data, maxPixels: Int, maxBytes: Int) -> CGImage? {
        guard png.count <= maxBytes, kind(of: png) == .png else { return nil }
        return thumbnail(of: png, type: "public.png", maxPixels: maxPixels)
    }

    public static func hash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Kinds

    static func kind(of data: Data) -> Kind? {
        let head = [UInt8](data.prefix(8))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if head.starts(with: Array("icns".utf8)) { return .icns }
        return isSVG(data) ? .svg : nil
    }

    /// UTF-8 text whose first element is `<svg`, after an optional XML declaration, document
    /// type, comments and white space.
    private static func isSVG(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        // (Decoding already dropped a byte order mark.)
        var rest = Substring(text)
        var isPrologue = true
        while isPrologue {
            rest = rest.drop(while: \.isWhitespace)
            if rest.hasPrefix("<?xml"), let end = rest.range(of: "?>") {
                rest = rest[end.upperBound...]
            } else if rest.hasPrefix("<!--"), let end = rest.range(of: "-->") {
                rest = rest[end.upperBound...]
            } else if rest.prefix(9).lowercased() == "<!doctype", let end = rest.firstIndex(of: ">") {
                // Told as an SVG so that `isSafe` can say why it is refused.
                rest = rest[rest.index(after: end)...]
            } else {
                isPrologue = false
            }
        }
        return rest.lowercased().hasPrefix("<svg")
    }

    // MARK: - SVG

    static let forbiddenSVGTokens = ["<script", "<foreignobject", "<!entity", "<!doctype", "@import", "<iframe", "<image"]

    /// No scripts, entities, embedded documents or images, and no reference that is not to
    /// the file's own fragments (`href="#…"`, `url(#…)`): drawing it reads nothing else.
    static func isSafe(svg: Data) -> Bool {
        let text = String(decoding: svg, as: UTF8.self).lowercased()
        guard !forbiddenSVGTokens.contains(where: text.contains) else { return false }
        let external = /href\s*=\s*["']?\s*[^#\s"']|url\(\s*["']?\s*[^#\s"')]/
        return text.firstMatch(of: external) == nil
    }

    /// The SVG drawn with its longest side at `maxPixels`.
    private static func draw(svg: Data, maxPixels: Int) -> CGImage? {
        guard let image = NSImage(data: svg), image.size.width >= 1, image.size.height >= 1,
              image.size.width <= CGFloat(maxSourcePixels), image.size.height <= CGFloat(maxSourcePixels)
        else { return nil }
        let scale = CGFloat(maxPixels) / max(image.size.width, image.size.height)
        let width = max(1, Int((image.size.width * scale).rounded()))
        let height = max(1, Int((image.size.height * scale).rounded()))
        let context = bitmap(width: width, height: height)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.current = previous
        return context.makeImage()
    }

    // MARK: - Bitmaps

    /// The largest image of the file, scaled down (never up) so its longest side is at most
    /// `maxPixels`. Nil when ImageIO reads another type than the bytes announced.
    private static func thumbnail(of data: Data, type: String, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type,
              let largest = sizes(in: source).max(by: { $0.side < $1.side }),
              largest.side >= 1, largest.side <= maxSourcePixels
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixels, largest.side),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, largest.index, options as CFDictionary)
    }

    /// Each image's longest side (an ICNS holds several).
    private static func sizes(in source: CGImageSource) -> [(index: Int, side: Int)] {
        (0..<CGImageSourceGetCount(source)).compactMap { index in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int
            else { return nil }
            return (index, max(width, height))
        }
    }

    private static func bitmap(width: Int, height: Int) -> CGContext {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    /// The image redrawn as plain 8-bit sRGB with alpha.
    private static func normalized(_ image: CGImage) -> CGImage {
        let context = bitmap(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()!
    }

    public static func png(of image: CGImage) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
