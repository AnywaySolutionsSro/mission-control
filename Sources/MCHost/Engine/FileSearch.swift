import Foundation
import MCProtocol

/// The `@` picker's file search for a session whose agent is not running: the host looks in
/// the session's folder itself rather than start an agent just to search.
///
/// - Bounded: at most `maxVisited` entries are looked at, `maxDepth` folders deep.
/// - Hidden entries and the usual build folders are skipped, and no symlink is followed.
/// - A match is a path that contains the query, letters folded; the paths are relative to
///   the folder, cleaned like the agent's own answers (`ClaudeReplies.isRelativePath`).
enum FileSearch {
    static let maxVisited = 20_000
    static let maxDepth = 8
    static let skipped: Set<String> = ["node_modules", ".build", "build", "DerivedData", "Pods", "target", "dist"]

    static func matches(_ query: String, in folder: String, limit: Int) -> [FileMatch] {
        guard let root = TranscriptTailer.realPath(folder),
              let walk = FileManager.default.enumerator(
                  at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        let wanted = query.lowercased()
        var found: [FileMatch] = []
        var visited = 0
        while found.count < limit, visited < maxVisited, let url = walk.nextObject() as? URL {
            visited += 1
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDirectory, skipped.contains(url.lastPathComponent) || walk.level >= maxDepth { walk.skipDescendants() }
            let relative = String(url.path.dropFirst(root.count + 1))
            guard ClaudeReplies.isRelativePath(relative), wanted.isEmpty || relative.lowercased().contains(wanted) else { continue }
            found.append(FileMatch(path: relative + (isDirectory ? "/" : ""), isDirectory: isDirectory))
        }
        return found
    }
}
