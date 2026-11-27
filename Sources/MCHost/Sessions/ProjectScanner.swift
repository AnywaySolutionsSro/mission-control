import Foundation
import MCProtocol

public enum ProjectScannerError: Error, Equatable, Sendable {
    case unreadableRoot(String)
}

/// Finds git projects: direct, non-hidden, non-symlink children of the roots that contain `.git`.
public struct ProjectScanner: Sendable {
    public static let maxProjects = 1000

    private let roots: [URL]

    public init(roots: [URL]) {
        self.roots = roots
    }

    public func scan() throws -> [ProjectInfo] {
        let fileManager = FileManager.default
        var found: [String: ProjectInfo] = [:]
        for root in roots {
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                ).filter(Self.isRealDirectory)
            } catch {
                throw ProjectScannerError.unreadableRoot(root.path)
            }
            for child in children {
                guard fileManager.fileExists(atPath: child.appendingPathComponent(".git").path) else { continue }
                found[child.path] = ProjectInfo(name: child.lastPathComponent, path: child.path)
            }
        }
        let sorted = found.values.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
        return Array(sorted.prefix(Self.maxProjects))
    }

    private static func isRealDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
