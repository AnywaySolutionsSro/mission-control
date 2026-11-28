import Foundation
import Synchronization

/// The host's own log on disk, for diagnosing what happened after the fact (review V2): one
/// timestamped line per message, secrets redacted (`LogRedaction`), in a 0700 folder of the
/// app's own. Bounded: past `maxBytes` the file becomes `<name>.1.log` and a new one starts,
/// so at most `files` files of `maxBytes` each are ever kept.
///
/// Writing never throws: the first failure is reported to `onFailure` (the unified log), and
/// later ones are not until a write succeeds again, so a full disk cannot flood it. The
/// folder is created inside the host's (prepared) root, never above it.
public final class RotatingLogFile: Sendable {
    public static let defaultMaxBytes = 2 << 20
    public static let defaultFiles = 2
    /// Longer messages are cut: one line can never fill a file.
    public static let maxMessageBytes = 4_096
    static let truncationMark = " …"

    public let directory: URL
    private let name: String
    private let maxBytes: Int
    private let files: Int
    private let clock: @Sendable () -> Date
    private let onFailure: @Sendable (String) -> Void
    private let failed = Mutex(false)

    public init(
        directory: URL,
        name: String = "host",
        maxBytes: Int = RotatingLogFile.defaultMaxBytes,
        files: Int = RotatingLogFile.defaultFiles,
        clock: @escaping @Sendable () -> Date = Date.init,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.directory = directory
        self.name = name
        self.maxBytes = max(maxBytes, Self.maxMessageBytes * 2)
        self.files = max(files, 1)
        self.clock = clock
        self.onFailure = onFailure
    }

    /// `<directory>/<name>.log`, then `<name>.1.log` (older), and so on.
    public func url(_ index: Int = 0) -> URL {
        directory.appendingPathComponent(index == 0 ? name + ".log" : "\(name).\(index).log")
    }

    public func write(_ message: String) {
        let line = Data((Self.stamp(clock()) + " " + Self.clean(message) + "\n").utf8)
        failed.withLock { failed in
            do {
                try append(line)
                failed = false
            } catch {
                guard !failed else { return }
                failed = true
                onFailure("host log: writing \(url().path) failed: \(error)")
            }
        }
    }

    // MARK: Lines

    /// One line: redacted, with control characters (and so line breaks) as spaces, cut at
    /// `maxMessageBytes`.
    static func clean(_ message: String) -> String {
        let flat = String(String.UnicodeScalarView(LogRedaction.redact(message).unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : scalar
        }))
        guard flat.utf8.count > maxMessageBytes else { return flat }
        var cut = Substring(flat).prefix(maxMessageBytes)
        while cut.utf8.count > maxMessageBytes { cut = cut.dropLast() }
        return cut + truncationMark
    }

    static func stamp(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
    }

    // MARK: Files

    private func append(_ line: Data) throws {
        try HostPaths.secureDirectory(directory.path)
        // Never through a link: the file is created 0600 or opened as the real file it is.
        let fd = open(url().path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LogFileError.cannotOpen(errno: errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let size = try handle.seekToEnd()
        if size > 0, Int(size) + line.count > maxBytes {
            try handle.close()
            try rotate()
            try append(line)
            return
        }
        try handle.write(contentsOf: line)
        try handle.close()
    }

    /// Drops the oldest file and moves every other one up a number.
    private func rotate() throws {
        let manager = FileManager.default
        let oldest = url(files - 1)
        if manager.fileExists(atPath: oldest.path) { try manager.removeItem(at: oldest) }
        for index in stride(from: files - 2, through: 0, by: -1) where manager.fileExists(atPath: url(index).path) {
            try manager.moveItem(at: url(index), to: url(index + 1))
        }
    }
}

enum LogFileError: Error, Equatable {
    case cannotOpen(errno: Int32)
}
