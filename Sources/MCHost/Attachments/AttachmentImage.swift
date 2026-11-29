import CoreGraphics
import Foundation
import ImageIO
import MCProtocol
import UniformTypeIdentifiers

/// Checks and re-encodes uploaded images. Only formats with a recognisable signature are
/// accepted; the image is decoded (orientation applied, at most `maxEdge` pixels on its
/// longer side) and written again as PNG, or JPEG for photos, with no metadata at all.
enum AttachmentImage {
    /// What an upload turned out to be.
    enum Verdict: Equatable {
        /// Re-encoded bytes and their extension (`png` or `jpg`).
        case image(Data, ext: String)
        /// Not an image of an accepted format: stored as a plain file.
        case file
        case refused(AttachmentErrorCode, String)
    }

    /// The formats decoded, by uniform type.
    static let accepted: Set<String> = [
        UTType.png.identifier, UTType.jpeg.identifier, UTType.heic.identifier, UTType.heif.identifier,
        UTType.gif.identifier, UTType.webP.identifier, UTType.tiff.identifier,
    ]
    /// Formats that keep JPEG: photographs.
    static let photos: Set<String> = [UTType.jpeg.identifier, UTType.heic.identifier, UTType.heif.identifier]
    /// Larger images are shrunk to this many pixels on their longer side.
    static let maxEdge = 4096
    /// Images with more pixels than this are refused before decoding (decompression bombs).
    static let maxPixels: Double = 64_000_000
    /// Neither side may be longer than this (a 1 × 60 000 000 strip is few pixels but a
    /// huge row for the decoder).
    static let maxSide = 16_384
    /// Animated images with more frames are refused (each one is parsed).
    static let maxFrames = 256
    static let jpegQuality = 0.9
    /// Nothing is decoded or cached while the header is read.
    static var headerOptions: CFDictionary { [kCGImageSourceShouldCache: false] as CFDictionary }

    /// The formats images are written in: JPEG for photos, PNG for the rest.
    struct Formats: Sendable {
        var photo = UTType.jpeg
        var other = UTType.png
        /// Images with more pixels are refused before decoding (decompression bombs).
        var maxPixels: Double = AttachmentImage.maxPixels
        var maxSide = AttachmentImage.maxSide
        var maxFrames = AttachmentImage.maxFrames
        /// A re-encoded image larger than this is refused (noise can grow when re-encoded).
        var maxOutputBytes = Int(AttachmentLimits.maxImageBytes)
        /// Decodes the first image, scaled down by the options. The only step that reads
        /// pixels, so a test counts its calls to prove a refused header decodes nothing.
        var decode: @Sendable (CGImageSource, CFDictionary) -> CGImage? = {
            CGImageSourceCreateThumbnailAtIndex($0, 0, $1)
        }
    }

    /// Decides what `data`, uploaded as `name`, is and re-encodes it when it is an image.
    static func classify(_ data: Data, name: String, formats: Formats = Formats()) -> Verdict {
        let source = CGImageSourceCreateWithData(data as CFData, headerOptions)
        if let source, let type = CGImageSourceGetType(source) as String?, accepted.contains(type) {
            return reencode(source, type: type, formats: formats)
        }
        if AttachmentLimits.isImageName(name) {
            return .refused(.notDecodable, "This image could not be read.")
        }
        // Names of unsupported formats were refused before the upload began.
        return .file
    }

    private static func reencode(_ source: CGImageSource, type: String, formats: Formats) -> Verdict {
        if let refusal = checkHeader(source, formats: formats) { return refusal }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let isPhoto = photos.contains(type)
        let output = isPhoto ? formats.photo : formats.other
        let properties: [CFString: Any] = isPhoto ? [kCGImageDestinationLossyCompressionQuality: jpegQuality] : [:]
        guard let image = formats.decode(source, options as CFDictionary),
              let encoded = encode(image, as: output, properties: properties)
        else { return .refused(.notDecodable, "This image could not be read.") }
        guard encoded.count <= formats.maxOutputBytes else {
            return .refused(.tooLarge, "This image is too large once converted.")
        }
        return .image(encoded, ext: isPhoto ? "jpg" : "png")
    }

    /// The checks made on the header alone, before a single pixel is decoded: a frame count,
    /// and the first image's width and height, each within `formats`' limits. Nil when the
    /// image may be decoded.
    static func checkHeader(_ source: CGImageSource, formats: Formats) -> Verdict? {
        let frames = CGImageSourceGetCount(source)
        guard frames > 0, let (width, height) = dimensions(source) else {
            return .refused(.notDecodable, "This image could not be read.")
        }
        guard frames <= formats.maxFrames else { return .refused(.tooLarge, "This image has too many frames.") }
        guard width <= formats.maxSide, height <= formats.maxSide else {
            return .refused(.tooLarge, "This image is too wide or too tall.")
        }
        guard Double(width) * Double(height) <= formats.maxPixels else {
            return .refused(.tooLarge, "This image has too many pixels.")
        }
        return nil
    }

    /// Width and height of the first image, from its header; nil when it has none.
    static func dimensions(_ source: CGImageSource) -> (Int, Int)? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, headerOptions) as? [CFString: Any]
        guard let width = properties?[kCGImagePropertyPixelWidth] as? Int,
              let height = properties?[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else { return nil }
        return (width, height)
    }

    /// `image` as `type`, with only `properties` (no metadata from the original).
    static func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any]) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
