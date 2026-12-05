import Darwin
import Foundation

/// Where a benchmark run writes: `result-<tag>.json` and `status-<tag>.txt` (the phase it is
/// in, for the loop script) in its own folder, `~/octopod-loop` in the app. The folder is
/// made 0700 and the files 0600, never through a link.
@MainActor
public struct BenchmarkOutput {
    static let folderName = "octopod-loop"

    let directory: URL
    /// The run's name in its files: its tag, or the time it started.
    let tag: String
    /// When the run started, ISO 8601.
    let timestamp: String
    private let log: @MainActor (String) -> Void

    init(directory: URL, tag: String?, date: Date, log: @escaping @MainActor (String) -> Void) {
        self.directory = directory
        self.log = log
        timestamp = ISO8601DateFormatter().string(from: date)
        self.tag = tag ?? Self.timeTag(date)
    }

    /// `20261205-142233`, in UTC.
    static func timeTag(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    /// `~/octopod-loop` under `home`.
    public static func folder(home: URL) -> URL {
        home.appendingPathComponent(folderName, isDirectory: true)
    }

    var resultURL: URL { directory.appendingPathComponent("result-\(tag).json") }
    var statusURL: URL { directory.appendingPathComponent("status-\(tag).txt") }

    func write(_ result: BenchmarkResult) {
        do {
            try save(try result.encoded(), to: resultURL)
            log("benchmark: wrote \(resultURL.lastPathComponent)")
        } catch {
            log("benchmark: could not write its result (\(error))")
        }
    }

    func status(_ phase: String) {
        try? save(Data((phase + "\n").utf8), to: statusURL)
    }

    private func save(_ data: Data, to url: URL) throws {
        try Self.prepare(directory)
        try Self.write(data, to: url.path)
    }

    /// The folder, made 0700 if missing; an existing one must be a real folder of this user.
    static func prepare(_ directory: URL) throws {
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw CocoaError(.fileWriteNoPermission)
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
    }

    /// Replaces the file's contents; refuses a link in its place.
    static func write(_ data: Data, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: data)
    }
}
