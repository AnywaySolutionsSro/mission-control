import Darwin
import Foundation

/// Where a config change keeps what it replaced (spec §15.4, R28): one folder per change in
/// the app's own data folder, `<app data>/config-backups/<name>/`, never beside the file,
/// so no agent loads a backup as a hook. Folders are mode 700 and files 600. A folder is
/// kept `keptFor` and then removed (`prune`).
///
/// The folder also holds `change.json` (`Manifest`): which message's change it backs up and
/// whether it was undone. That record, not the client, says what state a change is in.
struct ConfigBackups: Sendable {
    static let keptFor: TimeInterval = 30 * 86_400
    static let folderName = "config-backups"
    static let manifestName = "change.json"

    /// What a backup folder records about its change.
    struct Manifest: Codable, Equatable, Sendable {
        let messageId: UUID
        let appliedAt: Date
        let undone: Bool
    }

    enum Failure: Error, Equatable {
        case exists, notWritten
    }

    /// `<app data>/config-backups`.
    let root: URL

    init(root: URL) {
        self.root = root
    }

    // MARK: - Names

    /// `2026-11-29T10-42-07Z-1a2b3c4d`: the time (UTC) and the first eight hex digits of `id`.
    static func name(for id: UUID, at date: Date) -> String {
        stamp.string(from: date) + "-" + id.uuidString.lowercased().prefix(8)
    }

    func folder(for id: UUID, at date: Date) -> URL {
        root.appendingPathComponent(Self.name(for: id, at: date))
    }

    /// The folder called `name`, or nil when `name` is not one `name(for:at:)` makes.
    func folder(named name: String) -> URL? {
        Self.date(of: name) == nil ? nil : root.appendingPathComponent(name)
    }

    /// When the folder called `name` was named; nil for any other name.
    static func date(of name: String) -> Date? {
        let range = NSRange(location: 0, length: (name as NSString).length)
        guard namePattern.firstMatch(in: name, range: range) != nil else { return nil }
        return stamp.date(from: String(name.prefix(20)))
    }

    private static let namePattern = try! NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}Z-[0-9a-f]{8}$"#)

    private static var stamp: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        return formatter
    }

    // MARK: - Writing

    /// Makes `folder` (and the root) with mode 700. A folder that exists already is refused:
    /// one change never writes over another's backup.
    func create(_ folder: URL) throws(Failure) {
        try? FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard Self.makeFolder(root.path, exclusive: false), Self.makeFolder(folder.path, exclusive: true) else {
            throw FileManager.default.fileExists(atPath: folder.path) ? .exists : .notWritten
        }
    }

    private static func makeFolder(_ path: String, exclusive: Bool) -> Bool {
        if mkdir(path, 0o700) == 0 { return chmod(path, 0o700) == 0 }
        guard errno == EEXIST, !exclusive else { return false }
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// Writes a new file `name` in `folder`, mode 600; never over an existing one. `writeAll`
    /// writes the bytes to the open file (tests pass one that fails, as a full disk would).
    func write(
        _ data: Data, named name: String, in folder: URL, writeAll: (Data, Int32) -> Bool = ConfigWriter.writeAll
    ) throws(Failure) {
        let path = folder.appendingPathComponent(name).path
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .notWritten }
        defer { close(descriptor) }
        guard fchmod(descriptor, 0o600) == 0, writeAll(data, descriptor) else { throw .notWritten }
    }

    /// The backup file `name` of `folder`; nil when there is none.
    func read(named name: String, in folder: URL) -> Data? {
        ConfigWriter.readRegular(folder.appendingPathComponent(name).path, maxBytes: ConfigChangePolicy.maxBytes)?.data
    }

    func manifest(in folder: URL) -> Manifest? {
        guard let data = ConfigWriter.readRegular(folder.appendingPathComponent(Self.manifestName).path, maxBytes: 4096)?.data
        else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    /// Replaces the folder's record, atomically, mode 600.
    func save(_ manifest: Manifest, in folder: URL) throws(Failure) {
        guard let data = try? JSONEncoder().encode(manifest),
              ConfigWriter.replace(folder.appendingPathComponent(Self.manifestName).path, with: data, mode: 0o600)
        else { throw .notWritten }
    }

    /// Removes `folder` and what it holds (a change that was never written).
    func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Removes every backup folder named more than `keptFor` before `now`. Anything else in
    /// the root is left alone.
    func prune(now: Date) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names {
            guard let date = Self.date(of: name), now.timeIntervalSince(date) > Self.keptFor else { continue }
            remove(root.appendingPathComponent(name))
        }
    }
}
