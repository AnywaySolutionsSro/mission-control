import Darwin
import Foundation

/// The commit that was HEAD when each session started, one small file per session in a
/// 0700 directory of the host's (`<root>/review`), so "changes since the session started"
/// survives host restarts. Session ids and stored ids are checked; anything else is ignored.
public struct ReviewStartStore: Sendable {
    let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private static let maxSessionIdBytes = 128

    /// 40 (SHA-1) or 64 (SHA-256) lowercase hex digits.
    static func isCommitId(_ id: String) -> Bool {
        (id.utf8.count == 40 || id.utf8.count == 64)
            && id.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) }
    }

    /// The file of a session id made only of letters, digits and `-`.
    func url(for sessionId: String) -> URL? {
        let allowed = sessionId.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
        }
        guard allowed, (1...Self.maxSessionIdBytes).contains(sessionId.utf8.count) else { return nil }
        return directory.appendingPathComponent(sessionId)
    }

    /// Records `commit` for the session. False when the id, the commit or the directory is refused.
    @discardableResult
    public func record(_ commit: String, for sessionId: String) -> Bool {
        guard Self.isCommitId(commit), let url = url(for: sessionId),
              (try? HostPaths.secureDirectory(directory.path(percentEncoded: false))) != nil,
              (try? Data(commit.utf8).write(to: url, options: [.atomic])) != nil else { return false }
        return true
    }

    /// The recorded commit, if a valid one is recorded.
    public func commit(for sessionId: String) -> String? {
        guard let url = url(for: sessionId), let data = try? Data(contentsOf: url, options: []), data.count <= 64 else {
            return nil
        }
        let id = String(decoding: data, as: UTF8.self)
        return Self.isCommitId(id) ? id : nil
    }

    public func remove(_ sessionId: String) {
        guard let url = url(for: sessionId) else { return }
        unlink(url.path(percentEncoded: false))
    }
}
