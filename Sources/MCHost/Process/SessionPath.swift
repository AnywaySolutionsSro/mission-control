import Foundation

/// The `PATH` a session gets, cleaned of entries that only made sense for one shell.
public enum SessionPath {
    /// Version managers' per-shell folders (fnm creates one per shell and deletes it when the
    /// shell exits; a session holding one found no `node`).
    static let perShellMarkers = ["/fnm_multishells/", "/.nvm/current/"]
    static let homebrew = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]

    /// Drops per-shell and missing folders and duplicates, keeping the order, and makes sure
    /// Homebrew's folders are there (where `node`, `git` and friends usually live).
    public static func cleaned(
        _ path: String,
        isDirectory: (String) -> Bool = { var dir: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &dir) && dir.boolValue }
    ) -> String {
        var seen = Set<String>()
        var entries: [String] = []
        for entry in path.split(separator: ":").map(String.init) where !entry.isEmpty {
            guard !perShellMarkers.contains(where: entry.contains), isDirectory(entry), seen.insert(entry).inserted else {
                continue
            }
            entries.append(entry)
        }
        for entry in homebrew where !seen.contains(entry) && isDirectory(entry) {
            entries.append(entry)
        }
        return entries.joined(separator: ":")
    }
}
