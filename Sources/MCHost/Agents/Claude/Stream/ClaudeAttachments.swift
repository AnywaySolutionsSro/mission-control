import Darwin
import Foundation
import MCProtocol

/// The images a message names (`Mention.Kind.image`), read from the session's folder and
/// made into the `image` content blocks of its `user` line.
///
/// A mention is the client's word, and the file is whatever the project holds:
/// - **Confined.** The path is relative to the session's folder, has no empty, `.` or `..`
///   component and no hidden character, and is opened through the folder's real path with
///   no symlink followed anywhere on the way. Only a regular file is read. The one other
///   place an image may come from is the host's upload folder for the session: named by its
///   absolute path, a file directly inside that folder (`uploadName`), read the same way.
/// - **Bounded.** At most `maxImages` images, `maxImageBytes` each and `maxTotalBytes`
///   together, so the line stays inside the transport's limit once encoded.
/// - **The type is read, not believed.** The media type comes from the file's first bytes
///   and must be PNG, JPEG, GIF or WebP; the file's name plays no part.
///
/// One image that fails any of this refuses the whole message: the user is told, and
/// nothing is sent without an attachment they chose. Mentions of other kinds are not read.
enum ClaudeAttachments {
    static let maxImages = 10
    static let maxImageBytes = 3 << 20
    static let maxTotalBytes = 5 << 20
    static let chunkBytes = 65_536

    /// Why a message's images could not be attached: the text of `AgentFailure.refused`.
    enum Refusal: String, Error, Sendable {
        case tooMany = "too many images", path = "image path", unreadable = "image unreadable"
        case tooLarge = "image too large", type = "image type"
    }

    /// The image mentions of `mentions` under `folder` (or, by absolute path, directly in
    /// `uploads`), in order.
    static func images(_ mentions: [Mention], folder: String, uploads: String? = nil) -> Result<[ClaudeImage], Refusal> {
        let named = mentions.filter { $0.kind == .image }
        guard named.count <= maxImages else { return .failure(.tooMany) }
        guard let root = TranscriptTailer.realPath(folder) else { return .failure(.unreadable) }
        var images: [ClaudeImage] = []
        var budget = maxTotalBytes
        for mention in named {
            guard let path = mention.path, let full = located(path, root: root, uploads: uploads) else { return .failure(.path) }
            switch read(full, limit: min(maxImageBytes, budget)) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let data):
                guard let type = mediaType(of: data) else { return .failure(.type) }
                budget -= data.count
                images.append(ClaudeImage(mediaType: type, base64: data.base64EncodedString()))
            }
        }
        return .success(images)
    }

    /// Where a mentioned path is opened: under the folder's real path for a relative path,
    /// under the upload folder's real path for an upload's absolute path. Nil for any other.
    static func located(_ path: String, root: String, uploads: String?) -> String? {
        guard path.hasPrefix("/") else { return ClaudeReplies.isRelativePath(path) ? root + "/" + path : nil }
        guard let uploads, let name = uploadName(path, in: uploads), let real = TranscriptTailer.realPath(uploads) else { return nil }
        return real + "/" + name
    }

    /// The file name of `path` when it names a file directly inside `folder`: one clean
    /// component, no `..`, nothing hidden. Nil otherwise.
    static func uploadName(_ path: String, in folder: String) -> String? {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let name = String(path.dropFirst(prefix.count))
        return !name.contains("/") && ClaudeReplies.isRelativePath(name) ? name : nil
    }

    /// The file's bytes, at most `limit`. `path` is under a real folder: any symlink in it
    /// is refused, and so is anything but a regular file.
    static func read(_ path: String, limit: Int) -> Result<Data, Refusal> {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .failure(.unreadable) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .failure(.unreadable) }
        return read(descriptor: fd, limit: limit)
    }

    /// What `descriptor` holds, at most `limit` bytes. A read that fails is `unreadable`.
    static func read(descriptor fd: Int32, limit: Int) -> Result<Data, Refusal> {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: chunkBytes)
        while data.count <= limit {
            let count = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(data.count)) }
            guard count >= 0 else { return .failure(.unreadable) }
            // The end of the file.
            guard count > 0 else { return .success(data) }
            data.append(contentsOf: chunk[..<count])
        }
        return .failure(.tooLarge)
    }

    private static let signatures: [(type: String, offset: Int, bytes: [UInt8])] = [
        ("image/png", 0, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
        ("image/jpeg", 0, [0xFF, 0xD8, 0xFF]),
        ("image/gif", 0, Array("GIF87a".utf8)),
        ("image/gif", 0, Array("GIF89a".utf8)),
        ("image/webp", 8, Array("WEBP".utf8)),
    ]
    private static let riff = Array("RIFF".utf8)

    /// The media type the first bytes say: one of the four the API takes, or nil.
    static func mediaType(of data: Data) -> String? {
        let head = [UInt8](data.prefix(12))
        let match = signatures.first { signature in
            head.count >= signature.offset + signature.bytes.count
                && Array(head[signature.offset..<signature.offset + signature.bytes.count]) == signature.bytes
        }
        guard let match, match.offset == 0 || Array(head.prefix(riff.count)) == riff else { return nil }
        return match.type
    }
}
