import Foundation
import MCHost
import os

/// The app's unified-log channel (there is no console output in Sources).
public enum AppLog {
    static let app = Logger(subsystem: "MissionControl", category: "app")
    static let host = Logger(subsystem: "MissionControl", category: "host")

    /// Fixed messages written by the app itself.
    public static func notice(_ message: String) {
        app.notice("\(message, privacy: .public)")
    }

    /// Host engine messages, which can include paths and error details: kept private.
    @Sendable public static func hostMessage(_ message: String) {
        host.notice("\(message, privacy: .private)")
    }

    /// Host messages to the unified log and to a rotating file in `directory` (2 files of
    /// 2 MiB, secrets redacted): what happened can be read after the fact. A file that
    /// cannot be written is reported to the unified log once.
    public static func host(writingTo directory: URL) -> @Sendable (String) -> Void {
        let file = RotatingLogFile(directory: directory, onFailure: hostMessage)
        return { message in
            hostMessage(message)
            file.write(message)
        }
    }
}
