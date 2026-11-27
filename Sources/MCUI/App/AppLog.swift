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
}
