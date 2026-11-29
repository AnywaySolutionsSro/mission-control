import Darwin
import Foundation

/// The host's own copies of the broker program: `<data>/bin/octopod-agentd-<build>`.
///
/// A broker keeps running the build that started it, so an update installs its copy beside
/// the older ones. A copy is replaced through a rename and never written in place: a broker
/// that runs an older file keeps that file.
extension BrokerLauncher {
    /// The longest program that is installed. Anything longer is not a broker.
    static let maxBinaryBytes = 512 << 20
    static let binaryPrefix = BrokerArguments.program + "-"

    /// The folder that holds the installed copies.
    var binDirectory: URL { paths.dataRoot.appendingPathComponent("bin", isDirectory: true) }

    /// A name `hello`, `meta.json` and a file name accept: every byte that is not allowed in
    /// a build name becomes `_`, at most 64 bytes are kept, and nothing at all is `dev`.
    public static func buildName(_ build: String) -> String {
        let safe = build.utf8.prefix(64).map { byte -> UInt8 in
            guard BrokerProtocol.isBuildByte(byte) else { return UInt8(ascii: "_") }
            return byte
        }
        return safe.isEmpty ? "dev" : String(decoding: safe, as: UTF8.self)
    }

    /// Copies `bundled` (the app bundle's `octopod-agentd`) to
    /// `<data>/bin/octopod-agentd-<build>`, mode 0700, in a 0700 folder of this user, and
    /// returns where it is. When that file is already the same program, nothing is written.
    /// A link, a folder or another user's file at that path is refused and left alone.
    @discardableResult
    public func install(bundled: URL, build: String) throws -> URL {
        let target = paths.installedBinary(build: Self.buildName(build))
        try HostPaths.secureDirectory(binDirectory.path)
        let data = try Self.readProgram(bundled)
        if let existing = try HostPaths.existingFile(target.path), existing.mode == 0o700, existing.data == data { return target }
        try HostPaths.replaceAtomically(data, at: target.path, mode: 0o700)
        return target
    }

    /// Removes the installed copies of every build that is not in `builds`: the build of
    /// this app, and those that a broker's `meta.json` still names. Only regular files of
    /// this user that are named like a copy are removed, and only from a private folder.
    public func removeUnusedBinaries(inUse builds: Set<String>) {
        let folder = binDirectory
        guard SystemJournalFiles.isPrivateDirectory(folder.path), let names = try? SystemJournalFiles().list(folder) else { return }
        let kept = Set(builds.map { paths.installedBinary(build: Self.buildName($0)).lastPathComponent })
        for name in names where name.hasPrefix(Self.binaryPrefix) && !kept.contains(name) {
            let path = folder.appendingPathComponent(name, isDirectory: false).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { continue }
            unlink(path)
        }
    }

    /// The program to install, when it is a file of at most `maxBinaryBytes`.
    static func readProgram(_ url: URL, limit: Int = maxBinaryBytes) throws -> Data {
        let handle = try? FileHandle(forReadingFrom: url)
        defer { try? handle?.close() }
        guard let data = try? handle?.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw HostPathsError.unreadableSource(url.path)
        }
        return data
    }
}
