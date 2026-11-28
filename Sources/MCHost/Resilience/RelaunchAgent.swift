import Darwin
import Foundation

public enum RelaunchAgentError: Error, Equatable, Sendable {
    /// The app is not running from an `.app` bundle (for example under `swift run`).
    case invalidExecutable
    /// `~/Library/LaunchAgents` is not a real directory of ours.
    case insecureDirectory
}

/// A per-user LaunchAgent that starts the app at login and starts it again when it exits
/// with an error or a signal (a crash), but not after a clean quit. No admin rights: it is
/// one plist in `~/Library/LaunchAgents`, written only when the user turns it on and removed
/// when they turn it off. It takes effect from the next login; nothing is loaded now, so no
/// second copy of the app starts.
public struct RelaunchAgent: Sendable, Equatable {
    static let maxPathBytes = 1_024
    static let throttleSeconds = 30

    public let directory: URL
    public let label: String

    /// Nil for a bundle identifier that is not plain reverse-DNS.
    public init?(directory: URL, bundleIdentifier: String) {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard (3...200).contains(bundleIdentifier.utf8.count), bundleIdentifier.contains("."),
              bundleIdentifier.unicodeScalars.allSatisfy(allowed.contains),
              !bundleIdentifier.hasPrefix("."), !bundleIdentifier.hasSuffix(".")
        else { return nil }
        self.directory = directory
        label = bundleIdentifier + ".relaunch"
    }

    /// `~/Library/LaunchAgents`, for this app's bundle identifier.
    public static func standard(bundleIdentifier: String?, home: String = NSHomeDirectory()) -> RelaunchAgent? {
        bundleIdentifier.flatMap {
            RelaunchAgent(
                directory: URL(fileURLWithPath: home).appendingPathComponent("Library/LaunchAgents"),
                bundleIdentifier: $0)
        }
    }

    public var url: URL { directory.appendingPathComponent(label + ".plist") }

    /// The executable inside an app bundle (`…/Name.app/Contents/MacOS/Name`), absolute and
    /// plain; nil otherwise.
    public static func validatedExecutable(_ url: URL?) -> URL? {
        // A file URL's standardized path is always absolute.
        guard let path = url?.standardizedFileURL.path, path.utf8.count <= maxPathBytes,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              path.contains(".app/Contents/MacOS/")
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    func plist(executable: URL) throws -> Data {
        guard let program = Self.validatedExecutable(executable) else { throw RelaunchAgentError.invalidExecutable }
        let bundleId = String(label.dropLast(".relaunch".count))
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": [program.path],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "ThrottleInterval": Self.throttleSeconds,
            "AssociatedBundleIdentifiers": [bundleId],
        ]
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    /// True when a plist of ours is in place.
    public var isInstalled: Bool {
        (try? HostPaths.existingFile(url.path)) != nil
    }

    /// Writes (or rewrites) the plist, mode 0644, replacing it atomically. Refuses a symlink
    /// or another user's file at its path.
    public func install(executable: URL) throws {
        let data = try plist(executable: executable)
        try prepareDirectory()
        if let existing = try HostPaths.existingFile(url.path), existing.data == data, existing.mode == 0o644 {
            return
        }
        try HostPaths.replaceAtomically(data, at: url.path, mode: 0o644)
    }

    /// Removes the plist if it is there (a regular file of ours).
    public func remove() throws {
        guard try HostPaths.existingFile(url.path) != nil else { return }
        guard unlink(url.path) == 0 else { throw HostPathsError.writeFailed(url.path) }
    }

    /// Creates the directory (0755) if it is missing; refuses one that is a symlink or not ours.
    private func prepareDirectory() throws {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            guard mkdir(directory.path, 0o755) == 0, lstat(directory.path, &info) == 0 else {
                throw RelaunchAgentError.insecureDirectory
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw RelaunchAgentError.insecureDirectory
        }
    }
}
