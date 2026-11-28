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
    static let jpegQuality = 0.9

    /// The formats images are written in: JPEG for photos, PNG for the rest.
    struct Formats: Sendable {
        var photo = UTType.jpeg
        var other = UTType.png
        /// Images with more pixels are refused before decoding (decompression bombs).
        var maxPixels: Double = AttachmentImage.maxPixels
        /// A re-encoded image larger than this is refused (noise can grow when re-encoded).
        var maxOutputBytes = Int(AttachmentLimits.maxImageBytes)
    }

    /// Decides what `data`, uploaded as `name`, is and re-encodes it when it is an image.
    static func classify(_ data: Data, name: String, formats: Formats = Formats()) -> Verdict {
        let source = CGImageSourceCreateWithData(data as CFData, nil)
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
        guard CGImageSourceGetCount(source) > 0, let pixels = pixelCount(source) else {
            return .refused(.notDecodable, "This image could not be read.")
        }
        guard pixels <= formats.maxPixels else { return .refused(.tooLarge, "This image has too many pixels.") }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let isPhoto = photos.contains(type)
        let output = isPhoto ? formats.photo : formats.other
        let properties: [CFString: Any] = isPhoto ? [kCGImageDestinationLossyCompressionQuality: jpegQuality] : [:]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let encoded = encode(image, as: output, properties: properties)
        else { return .refused(.notDecodable, "This image could not be read.") }
        guard encoded.count <= formats.maxOutputBytes else {
            return .refused(.tooLarge, "This image is too large once converted.")
        }
        return .image(encoded, ext: isPhoto ? "jpg" : "png")
    }

    /// Width × height of the first image, from its header; nil when it has none.
    static func pixelCount(_ source: CGImageSource) -> Double? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let width = properties?[kCGImagePropertyPixelWidth] as? Int,
              let height = properties?[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else { return nil }
        return Double(width) * Double(height)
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
