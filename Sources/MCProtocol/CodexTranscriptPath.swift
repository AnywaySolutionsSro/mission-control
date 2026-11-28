import Foundation

/// Where Codex keeps a session's rollout: `<home>/.codex/sessions/…/rollout-*.jsonl`.
///
/// Hook payloads are written by the agent, so `transcript_path` is untrusted. Both
/// `mc-hook` and the host check it here before anything uses it. The check is lexical:
/// a reader must still open the file without following symlinks.
public enum CodexTranscriptPath {
    public static let maxBytes = 1_024
    static let sessionsDirectory = "/.codex/sessions/"
    static let filePrefix = "rollout-"
    static let fileSuffix = ".jsonl"

    /// The absolute path when `raw` names a rollout file under `home`'s Codex sessions
    /// directory, otherwise `nil`. A leading `~/` means `home`. Refused: control characters,
    /// empty, `.` or `..` components, and anything over `maxBytes`.
    public static func validated(_ raw: String, home: String) -> String? {
        guard home.hasPrefix("/"), !raw.isEmpty, raw.utf8.count <= maxBytes, !hasControlCharacters(raw) else {
            return nil
        }
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home
        let path = raw.hasPrefix("~/") ? base + raw.dropFirst() : raw
        let root = base + sessionsDirectory
        // Bytes, not Characters: String comparison treats canonically equivalent spellings
        // as equal, and the file system does not.
        guard path.utf8.starts(with: root.utf8), path.utf8.count <= maxBytes else { return nil }
        // `root` ends in "/", so the cut falls on a character boundary.
        let rest = String(decoding: path.utf8.dropFirst(root.utf8.count), as: UTF8.self)
        let components = rest.split(separator: "/", omittingEmptySubsequences: false)
        // `split` never returns an empty array, so `last` is the file name.
        let file = components[components.count - 1]
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              file.hasPrefix(filePrefix), file.hasSuffix(fileSuffix),
              file.count > filePrefix.count + fileSuffix.count
        else { return nil }
        return path
    }

    /// C0 controls (newline and tab included), DEL and the C1 controls.
    public static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
    }
}
