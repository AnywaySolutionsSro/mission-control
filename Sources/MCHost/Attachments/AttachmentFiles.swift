import Darwin
import Foundation
import MCProtocol

/// File-system helpers for stored attachments: names the host generates, private
/// directories and files, and the sweep of old folders.
enum AttachmentFiles {
    /// The incoming (partial) uploads, beside the session folders.
    static let incoming = ".incoming"
    static let maxStemBytes = 40
    static let maxExtensionBytes = 10
    private static let maxSessionIdBytes = 128

    /// A session id that can name a folder: ASCII letters, digits and `-`, 1–128 bytes.
    static func isSafeSessionId(_ id: String) -> Bool {
        (1...maxSessionIdBytes).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            isAlphanumeric(byte) || byte == UInt8(ascii: "-")
        }
    }

    /// `<stem>-<8 random hex>.<ext>`: the stem keeps only letters, digits, `-` and `_` of the
    /// client's name (never its path), the extension is `ext` or the name's own, made safe.
    static func storedName(for clientName: String, ext: String? = nil) -> String {
        let base = (clientName as NSString).lastPathComponent
        let stem = safe((base as NSString).deletingPathExtension, maxBytes: maxStemBytes)
        let suffix = String(format: "%08x", UInt32.random(in: .min ... .max))
        let chosen = safe(ext ?? (base as NSString).pathExtension, maxBytes: maxExtensionBytes).lowercased()
        let name = (stem.isEmpty ? "attachment" : stem) + "-" + suffix
        return chosen.isEmpty ? name : name + "." + chosen
    }

    /// Only ASCII letters, digits, `-` and `_`; everything else is dropped. Capped at `maxBytes`.
    static func safe(_ raw: String, maxBytes: Int) -> String {
        let kept = raw.utf8.filter { isAlphanumeric($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }
        return String(decoding: kept.prefix(maxBytes), as: UTF8.self)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    /// Creates `url` (0700) or checks an existing one is a private directory of ours.
    static func privateDirectory(_ url: URL) throws {
        try HostPaths.secureDirectory(url.path)
    }

    /// Writes `data` to a new file (0600); never replaces or follows anything.
    static func writeNew(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostPathsError.writeFailed(url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    /// A new, empty file (0600) open for writing.
    static func createPart(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostPathsError.writeFailed(url.path) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// The folders directly in `root` (not the incoming one) and when each last changed.
    static func folders(in root: URL) -> [(url: URL, modified: Date)] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? []
        return entries.compactMap { url in
            guard url.lastPathComponent != incoming,
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate
            else { return nil }
            return (url, modified)
        }
    }
}
