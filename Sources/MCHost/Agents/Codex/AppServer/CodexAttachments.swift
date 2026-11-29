import Darwin
import Foundation
import MCProtocol

/// The files a message names (`Mention.Kind.image`, `.file`), checked before their paths
/// are handed to Codex, which opens them itself.
///
/// A mention is the client's word, and the file is whatever the project holds:
/// - **Confined.** The path is relative to the session's folder, has no empty, `.` or `..`
///   part and no hidden character, and is opened through the folder's real path with no
///   symlink followed anywhere on the way. An image may also be a file directly inside the
///   host's upload folder for the session, named by its absolute path
///   (`ClaudeAttachments.located`).
/// - **What it is.** An image must be a regular file of at most `maxImageBytes`. A file
///   mention must be a regular file or a folder.
///
/// One mention that fails refuses the whole message. The path handed on is the one that was
/// opened: the folder's real path and the relative path.
///
/// The check and Codex's own open are two opens. A file swapped for a symlink between them
/// is not caught here: Codex's sandbox is what bounds its read then.
enum CodexAttachments {
    static let maxImageBytes = 20 << 20

    /// Why a message's files could not be named to Codex: the text of `AgentFailure.refused`.
    enum Refusal: String, Error, Sendable {
        case path = "mention path", unreadable = "mention unreadable", tooLarge = "image too large"
    }

    /// The path of every image and file mention of `mentions` under `folder` (an image also
    /// directly in `uploads`), in order.
    static func paths(_ mentions: [Mention], folder: String, uploads: String? = nil) -> Result<[String], Refusal> {
        guard let root = TranscriptTailer.realPath(folder) else { return .failure(.unreadable) }
        var paths: [String] = []
        for mention in mentions where mention.kind == .image || mention.kind == .file {
            let given = mention.path ?? ""
            guard mention.kind == .image || !given.hasPrefix("/"),
                  let path = ClaudeAttachments.located(given, root: root, uploads: uploads)
            else { return .failure(.path) }
            if let refusal = check(path, image: mention.kind == .image) { return .failure(refusal) }
            paths.append(path)
        }
        return .success(paths)
    }

    /// Nil when `path`, under a real folder, may be named: it opens with no symlink followed,
    /// and is a regular file (within the size limit for an image) or, for a file mention, a folder.
    static func check(_ path: String, image: Bool) -> Refusal? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .unreadable }
        defer { close(fd) }
        var info = stat()
        let known = fstat(fd, &info) == 0
        let kind = info.st_mode & S_IFMT
        guard known, kind == S_IFREG || (!image && kind == S_IFDIR) else { return .unreadable }
        return image && info.st_size > off_t(maxImageBytes) ? .tooLarge : nil
    }
}

/// The files a session checks. A session holds one, so a test can put another in its place.
struct CodexFiles: Sendable {
    var mentions: @Sendable (_ mentions: [Mention], _ folder: String, _ uploads: String?) -> Result<[String], CodexAttachments.Refusal>

    static let real = CodexFiles(mentions: { CodexAttachments.paths($0, folder: $1, uploads: $2) })
}
