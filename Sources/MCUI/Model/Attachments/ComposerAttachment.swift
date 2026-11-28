import Foundation
import ImageIO
import MCCore
import MCProtocol
import UniformTypeIdentifiers

/// Something the user handed the composer: a file (picked, dropped or copied in Finder) or
/// image bytes (a screenshot pasted from the clipboard).
public enum AttachmentCandidate: Hashable, Sendable {
    case file(URL)
    case imageData(Data)
}

/// One attachment in the composer. The client keeps its own copy (`localURL`), so the
/// thumbnail survives the original being moved, and the bubble can show it after sending.
public struct ComposerAttachment: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case ready
        /// The share uploaded so far, 0…1.
        case uploading(Double)
        /// Stored on the host at `path`.
        case uploaded(path: String)
        /// Cannot be sent as it is (too big, unsupported, unreadable): the user removes it.
        case refused(String)
        /// The upload failed; Send tries again.
        case failed(String)
    }

    public let id: UUID
    public let name: String
    public let kind: AttachmentKind
    public let localURL: URL
    public let sizeBytes: Int64
    /// A small PNG (at most `AttachmentIntake.thumbnailPixels` on its longer side).
    public let thumbnail: Data?
    public var state: State

    public var isRefused: Bool {
        if case .refused = state { return true }
        return false
    }

    public var hostPath: String? {
        if case .uploaded(let path) = state { return path }
        return nil
    }

    /// The text under a chip: the problem, the upload's progress or the file's size.
    public var caption: String {
        switch state {
        case .ready, .uploaded: ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        case .uploading(let share): "Uploading \(Int((min(max(share, 0), 1) * 100).rounded()))%"
        case .refused(let reason), .failed(let reason): reason
        }
    }
}

/// Turns candidates into composer attachments: checks them against the host's limits,
/// copies them into the client's own folder (0600) and makes thumbnails.
enum AttachmentIntake {
    static let thumbnailPixels = 160
    static let pastedName = "Pasted image.png"

    enum Refusal {
        static let folder = "Folders can't be attached"
        static let unreadable = "Can't read this file"
        static let image = "This image could not be read"
        static let unsupported = "Unsupported image type"
        static let empty = "The file is empty"
        static let sensitive = "May hold secrets, not attached"

        static func tooLarge(_ name: String) -> String {
            AttachmentLimits.isImageName(name) ? "Too big (images up to 30 MB)" : "Too big (files up to 10 MB)"
        }
    }

    /// The attachment for `candidate`, refused when it cannot be sent.
    static func make(_ candidate: AttachmentCandidate, in folder: URL) -> ComposerAttachment {
        switch candidate {
        case .file(let url): fromFile(url, in: folder)
        case .imageData(let data): fromImageData(data, in: folder)
        }
    }

    static func fromFile(_ url: URL, in folder: URL) -> ComposerAttachment {
        let name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
        let size = Int64(values?.fileSize ?? 0)
        let refusal: String? =
            if values?.isDirectory == true { Refusal.folder }
            else if values?.isRegularFile != true { Refusal.unreadable }
            else if size == 0 { Refusal.empty }
            else if size > AttachmentLimits.maxBytes(forName: name) { Refusal.tooLarge(name) }
            else if AttachmentLimits.isUnsupportedName(name) { Refusal.unsupported }
            else if SensitiveNames.isSensitive(component: name) { Refusal.sensitive }
            else { nil }
        if let refusal {
            return ComposerAttachment(
                id: UUID(), name: name, kind: kind(of: name), localURL: url, sizeBytes: size, thumbnail: nil,
                state: .refused(refusal))
        }
        guard let data = try? Data(contentsOf: url) else {
            return refused(name, url: url, size: size, reason: Refusal.unreadable)
        }
        return keep(data, name: name, in: folder)
    }

    /// A pasted image, written as PNG (a screenshot's TIFF would be many times larger).
    static func fromImageData(
        _ data: Data, in folder: URL, limit: Int64 = AttachmentLimits.maxImageBytes
    ) -> ComposerAttachment {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              pixelCount(source) <= maxPastedPixels,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let png = encodePNG(image)
        else { return refused(pastedName, url: folder, size: Int64(data.count), reason: Refusal.image) }
        guard Int64(png.count) <= limit else {
            return refused(pastedName, url: folder, size: Int64(png.count), reason: Refusal.tooLarge(pastedName))
        }
        return keep(png, name: pastedName, in: folder)
    }

    /// Writes the client's copy and makes the thumbnail (an image that has none is refused).
    private static func keep(_ data: Data, name: String, in folder: URL) -> ComposerAttachment {
        let kind = kind(of: name)
        let thumbnail = kind == .image ? thumbnail(of: data) : nil
        if kind == .image, thumbnail == nil {
            return refused(name, url: folder, size: Int64(data.count), reason: Refusal.image)
        }
        let id = UUID()
        let copy = folder.appendingPathComponent(id.uuidString + "." + safeExtension(name))
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: copy, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        } catch {
            return refused(name, url: folder, size: Int64(data.count), reason: Refusal.unreadable)
        }
        return ComposerAttachment(
            id: id, name: name, kind: kind, localURL: copy, sizeBytes: Int64(data.count), thumbnail: thumbnail,
            state: .ready)
    }

    private static func refused(_ name: String, url: URL, size: Int64, reason: String) -> ComposerAttachment {
        ComposerAttachment(
            id: UUID(), name: name, kind: kind(of: name), localURL: url, sizeBytes: size, thumbnail: nil,
            state: .refused(reason))
    }

    /// Pasted images with more pixels are refused before decoding (any app can fill the
    /// pasteboard).
    static let maxPastedPixels: Double = 64_000_000

    /// Width × height from the image's header; infinite when it has none.
    static func pixelCount(_ source: CGImageSource) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let width = properties?[kCGImagePropertyPixelWidth] as? Double,
              let height = properties?[kCGImagePropertyPixelHeight] as? Double
        else { return .infinity }
        return width * height
    }

    static func kind(of name: String) -> AttachmentKind {
        AttachmentLimits.isImageName(name) ? .image : .file
    }

    /// The name's extension when it is plain letters and digits, else `bin`.
    static func safeExtension(_ name: String) -> String {
        let ext = AttachmentLimits.fileExtension(name)
        let isPlain = !ext.isEmpty && ext.count <= 10 && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return isPlain ? ext : "bin"
    }

    /// A small PNG of the image in `data`, orientation applied; nil when it does not decode.
    static func thumbnail(of data: Data) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return encodePNG(image)
    }

    static func encodePNG(_ image: CGImage, type: UTType = .png) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
