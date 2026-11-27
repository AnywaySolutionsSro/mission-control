import Foundation
import MCProtocol

public enum ProjectScannerError: Error, Equatable, Sendable {
    case unreadableRoot(String)
}

/// Finds git projects: direct, non-hidden, non-symlink children of the roots that contain `.git`.
public struct ProjectScanner: Sendable {
    public static let maxProjects = 1000
    /// Direct children examined across all roots before the scan stops.
    static let maxScanned = 5000

    private let roots: [URL]
    private let attributes: @Sendable (URL) throws -> URLResourceValues

    public init(roots: [URL]) {
        self.init(roots: roots) { url in
            try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        }
    }

    init(roots: [URL], attributes: @escaping @Sendable (URL) throws -> URLResourceValues) {
        self.roots = roots
        self.attributes = attributes
    }

    public func scan() throws -> [ProjectInfo] {
        let fileManager = FileManager.default
        var found: [String: ProjectInfo] = [:]
        var scanned = 0
        scanning: for root in roots {
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                throw ProjectScannerError.unreadableRoot(root.path)
            }
            for child in children {
                guard scanned < Self.maxScanned else { break scanning }
                scanned += 1
                guard isRealDirectory(child) else { continue }
                guard fileManager.fileExists(atPath: child.appendingPathComponent(".git").path) else { continue }
                found[child.path] = ProjectInfo(name: child.lastPathComponent, path: child.path)
            }
        }
        let sorted = found.values.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
        return Array(sorted.prefix(Self.maxProjects))
    }

    /// A child whose attributes cannot be read is skipped, not fatal.
    private func isRealDirectory(_ url: URL) -> Bool {
        guard let values = try? attributes(url) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
