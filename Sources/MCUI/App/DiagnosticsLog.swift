import Foundation

/// Where performance diagnostics write `client-perf.log` (FEEL4).
///
/// While this Mac runs the host (the Studio), the log goes in the host's own logs folder,
/// beside `host.log`. Otherwise (a laptop client, or while no role is chosen) the host's
/// folder is not in use, so the log goes in the user's logs folder, `~/Library/Logs/Octopod`.
/// Either folder is created 0700 and the file 0600 on the first write (`RotatingLogFile`).
@MainActor
public struct DiagnosticsLog {
    /// The host's logs folder, when the launch options name one.
    let hostLogs: URL?
    /// The folder used when the host's is not: `~/Library/Logs/Octopod` in the app, a
    /// temporary folder in tests, nil for nowhere.
    let userLogs: URL?
    /// This Mac's role: the running one, else the saved one.
    let role: @MainActor () -> AppRole?
    /// The home folder, shown as `~`.
    let home: String
    /// Shows the log in Finder; nil shows nothing (tests that do not record it).
    let revealer: (any ArtifactRevealing)?

    /// `Logs/Octopod` in the user's `library` folder.
    public static func userLogsFolder(library: URL) -> URL {
        library.appendingPathComponent("Logs", isDirectory: true).appendingPathComponent("Octopod", isDirectory: true)
    }

    /// The folder for `role`: the host's while the role runs the host and the host has one,
    /// else `userLogs`.
    static func folder(role: AppRole?, hostLogs: URL?, userLogs: URL?) -> URL? {
        if role?.runsHost == true, let hostLogs { return hostLogs }
        return userLogs
    }

    public var folder: URL? {
        Self.folder(role: role(), hostLogs: hostLogs, userLogs: userLogs)
    }

    /// `client-perf.log` in `folder`.
    public var file: URL? {
        folder?.appendingPathComponent(PerfDiagnostics.logName + ".log")
    }

    /// The file's path as Settings shows it, with the home folder as `~`.
    public var displayPath: String? {
        file.map { Self.display($0.path, home: home) }
    }

    static func display(_ path: String, home: String) -> String {
        guard !home.isEmpty, home != "/", path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// Lines to the log, or nil when there is no folder.
    func writer() -> ((String) -> Void)? {
        folder.map(PerfDiagnostics.logWriter(directory:))
    }

    /// Shows the log in Finder, or its folder before the first line is written (or the
    /// folder above it, before the folder exists).
    public func reveal(fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        guard let revealer, let file else { return }
        let shown = [file, file.deletingLastPathComponent(), file.deletingLastPathComponent().deletingLastPathComponent()]
            .first { fileExists($0.path) }
        if let shown { revealer.activateFileViewerSelecting([shown]) }
    }
}
