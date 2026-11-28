import CryptoKit
import Foundation

/// Packs a bundle or directory into a zip with `ditto` (resource forks and extended
/// attributes sequestered, so code signatures survive), and hashes files.
struct ArtifactPacker: Sendable {
    static let ditto = URL(fileURLWithPath: "/usr/bin/ditto")
    static let hashBlockBytes = 1 << 20

    enum Failure: Error, Equatable {
        case packFailed
    }

    let runner: any ProcessRunning

    /// `ditto -c -k --sequesterRsrc --keepParent <source> <zip>`: an argument array, never a shell.
    static func packArguments(source: String, zip: String) -> [String] {
        ["-c", "-k", "--sequesterRsrc", "--keepParent", source, zip]
    }

    func pack(_ source: String, into zip: URL) async throws {
        let result = try await runner.run(Self.ditto, Self.packArguments(source: source, zip: zip.path), stdin: nil)
        guard result.status == 0 else { throw Failure.packFailed }
    }

    /// Lowercase hex SHA-256 of the file, read in 1 MiB blocks.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let block = try handle.read(upToCount: hashBlockBytes), !block.isEmpty {
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// A token bucket: `capacity` reads at once, refilled at `perSecond`.
struct TokenBucket: Sendable {
    let capacity: Double
    let perSecond: Double
    private var tokens: Double
    private var last: Date

    init(capacity: Double, perSecond: Double, now: Date) {
        self.capacity = capacity
        self.perSecond = perSecond
        tokens = capacity
        last = now
    }

    /// Takes one token if there is one.
    mutating func take(now: Date) -> Bool {
        tokens = min(capacity, tokens + max(0, now.timeIntervalSince(last)) * perSecond)
        last = now
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}
