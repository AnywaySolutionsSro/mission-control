import Foundation

/// Composer attachments (W3-IMG): screenshots, images and files the user sends with a
/// message. The client uploads each one in chunks (`beginAttachment`, `attachmentChunk`…,
/// `endAttachment`), the host stores it in the session's own folder and answers with its
/// path, and the message typed into the session names that path on its own line.
public enum AttachmentLimits {
    /// The most one `attachmentChunk` carries. Base64 makes it about 683 KiB on the wire,
    /// well inside `LineCodec.maxLineBytes`.
    public static let chunkBytes = 512 * 1024
    /// The largest image accepted (it is re-encoded on the host).
    public static let maxImageBytes: Int64 = 30 * 1024 * 1024
    /// The largest other file accepted.
    public static let maxFileBytes: Int64 = 10 * 1024 * 1024
    /// Attachments one message may carry.
    public static let maxPerMessage = 10
    /// The longest file name accepted (bytes); only a sanitized part of it is ever used.
    public static let maxNameBytes = 255

    /// Image types the host decodes and re-encodes, by extension.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tif", "tiff"]
    /// Image formats refused outright (no decoder the host trusts, or raw camera data).
    public static let unsupportedImageExtensions: Set<String> = [
        "bmp", "ico", "icns", "tga", "psd", "jp2", "exr", "dng", "cr2", "nef", "arw", "raw",
    ]

    /// The cap for a file called `name`: images may be larger (the host shrinks them).
    public static func maxBytes(forName name: String) -> Int64 {
        isImageName(name) ? maxImageBytes : maxFileBytes
    }

    public static func isImageName(_ name: String) -> Bool {
        imageExtensions.contains(fileExtension(name))
    }

    public static func isUnsupportedName(_ name: String) -> Bool {
        unsupportedImageExtensions.contains(fileExtension(name))
    }

    /// The lowercased extension of the name's last path component.
    public static func fileExtension(_ name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }
}

public enum AttachmentKind: String, Codable, Sendable, Hashable, CaseIterable {
    case image, file

    /// A newer host's kind decodes as `.file`.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .file
    }
}

/// Why the host refused an upload. The upload is discarded with every refusal.
public enum AttachmentErrorCode: String, Codable, Sendable, Hashable, CaseIterable {
    /// Over `AttachmentLimits` (declared, received or after decoding).
    case tooLarge
    /// A format the host does not accept.
    case unsupported
    /// Named or detected as an image, but it does not decode.
    case notDecodable
    /// The received bytes do not hash to the declared SHA-256.
    case hashMismatch
    /// A chunk arrived out of order.
    case outOfOrder
    /// No such upload on this connection.
    case unknownUpload
    /// The session is not known to the host.
    case unknownSession
    /// A malformed request (bad name, hash, size or chunk), or one that came incomplete.
    case invalid
    /// Too many uploads at once.
    case busy
    /// The host could not write the file.
    case storageFailed

    /// A newer host's code decodes as `.invalid`.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .invalid
    }
}

/// An upload the host stored: the absolute path on the host the message will name.
public struct AttachmentStored: Codable, Sendable, Hashable {
    public let uploadId: UUID
    public let path: String
    public let kind: AttachmentKind
    public let sizeBytes: Int64

    public init(uploadId: UUID, path: String, kind: AttachmentKind, sizeBytes: Int64) {
        self.uploadId = uploadId
        self.path = path
        self.kind = kind
        self.sizeBytes = sizeBytes
    }
}

/// The message typed into the session: the user's text, then each attachment's host path
/// on its own line (Claude Code and Codex both read files by path).
public enum AttachmentPrompt {
    public static func text(_ text: String, paths: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = paths.joined(separator: "\n")
        guard !paths.isEmpty else { return trimmed }
        return trimmed.isEmpty ? list : trimmed + "\n\n" + list
    }
}
