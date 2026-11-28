import Foundation

/// Lists and unpacks a zip made by the host's `ditto -c -k --keepParent`.
public protocol ArchiveExtracting: Sendable {
    /// Every entry name in the zip.
    func entries(of zip: URL) async throws -> [String]
    /// Unpacks `zip` into the existing, empty `directory`.
    func extract(_ zip: URL, into directory: URL) async throws
}

public enum ArchiveError: Error, Equatable, Sendable {
    case toolFailed(String)
}

/// `zipinfo -1` to list, `ditto -x -k` to unpack (signatures and extended attributes kept).
public struct DittoExtractor: ArchiveExtracting {
    static let zipinfo = URL(fileURLWithPath: "/usr/bin/zipinfo")
    static let ditto = URL(fileURLWithPath: "/usr/bin/ditto")
    /// The most entry-list output read (a bundle with ~100k files fits).
    static let maxListingBytes = 32 << 20

    public init() {}

    static func extractArguments(zip: String, directory: String) -> [String] {
        ["-x", "-k", zip, directory]
    }

    public func entries(of zip: URL) async throws -> [String] {
        let output = try await Self.run(Self.zipinfo, ["-1", zip.path])
        return String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    public func extract(_ zip: URL, into directory: URL) async throws {
        _ = try await Self.run(Self.ditto, Self.extractArguments(zip: zip.path, directory: directory.path))
    }

    /// Runs the tool with an argument array, off the cooperative pool, and returns its
    /// stdout. Output past the cap closes the pipe, so the tool fails rather than hangs.
    static func run(_ executable: URL, _ arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try runBlocking(executable, arguments) })
            }
        }
    }

    private static func runBlocking(_ executable: URL, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = try output.fileHandleForReading.read(upToCount: maxListingBytes) ?? Data()
        try? output.fileHandleForReading.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ArchiveError.toolFailed(executable.lastPathComponent)
        }
        return data
    }
}
