import Foundation

extension ReadScope {
    /// Where `path` (absolute, or relative to the cwd) lies for a file served to a client
    /// for review: inside the project only (by path and by file identity, symlinks
    /// resolved), never under a toolchain root; secrets are `.sensitive`.
    public func reviewPlace(of path: String) -> Place {
        place(projectPath: path)
    }
}
