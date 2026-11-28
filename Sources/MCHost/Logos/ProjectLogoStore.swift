import Darwin
import Foundation
import MCProtocol

/// The host's project logos: one PNG per project in a private directory (0700, files 0600),
/// named by the SHA-256 of the project's path. Only `LogoRasterizer` output is ever written,
/// through a temporary file renamed into place, so a reader never sees half a logo.
struct ProjectLogoStore: Sendable {
    let directory: URL
    /// Each project's logo hash, once looked up (`nil` inside: it has none).
    private var hashes: [String: String?] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    func fileURL(for projectPath: String) -> URL {
        directory.appendingPathComponent(LogoRasterizer.hash(of: Data(projectPath.utf8)) + ".png")
    }

    /// The hash of the project's logo, nil when it has none.
    mutating func hash(of projectPath: String) -> String? {
        if let known = hashes[projectPath] { return known }
        let hash = png(of: projectPath).map(LogoRasterizer.hash(of:))
        hashes[projectPath] = .some(hash)
        return hash
    }

    /// The stored PNG: a regular file within the size bound, never read through a symlink.
    func png(of projectPath: String) -> Data? {
        try? ProjectFiles.readRegularFile(fileURL(for: projectPath).path, refusingOver: ProjectLogoLimits.maxPNGBytes).get()
    }

    mutating func set(_ logo: RasterizedLogo, for projectPath: String) throws {
        try HostPaths.secureDirectory(directory.path)
        let target = fileURL(for: projectPath)
        try Self.replace(target, with: logo.png, through: target.appendingPathExtension("tmp-" + UUID().uuidString))
        hashes[projectPath] = .some(logo.hash)
    }

    mutating func clear(_ projectPath: String) {
        unlink(fileURL(for: projectPath).path)
        hashes[projectPath] = .some(nil)
    }

    /// Writes `data` to the new file `temporary` (0600, never through a symlink) and renames
    /// it over `target`.
    static func replace(_ target: URL, with data: Data, through temporary: URL) throws {
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw HostPathsError.writeFailed(temporary.path) }
        defer { close(descriptor) }
        try HostPaths.writeAll(data, fd: descriptor, path: temporary.path)
        guard rename(temporary.path, target.path) == 0 else {
            unlink(temporary.path)
            throw HostPathsError.writeFailed(target.path)
        }
    }
}
