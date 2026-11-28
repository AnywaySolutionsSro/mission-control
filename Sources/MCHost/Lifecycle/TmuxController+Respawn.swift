import Foundation

/// Restarting the program in a session's pane while the tmux session (and so the host's
/// session) stays: `remain-on-exit` keeps the pane when the agent exits, `respawn-pane`
/// runs the new command line in it.
extension TmuxController {
    func setRemainOnExit(name: String, _ remain: Bool) async throws {
        try Self.validate(name: name)
        try await execute(["set-option", "-w", "-t", Self.paneTarget(name), "remain-on-exit", remain ? "on" : "off"])
    }

    /// True once the pane's program has exited (and the pane remains).
    func paneIsDead(name: String) async throws -> Bool {
        try Self.validate(name: name)
        let result = try await execute(["display-message", "-p", "-t", Self.paneTarget(name), "#{pane_dead}"])
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Runs `command` (an argument array, never a shell string) in the session's pane,
    /// killing whatever still runs there. As for a new session, the command runs without the
    /// agent and secret variables of the app or the tmux server (`scrubPrefix`).
    func respawn(name: String, cwd: URL, env: [String: String], command: [String]) async throws {
        try Self.validate(name: name)
        guard !command.isEmpty else { throw TmuxError.emptyCommand }
        var args = ["respawn-pane", "-k", "-t", Self.paneTarget(name), "-c", cwd.path]
        for (key, value) in env.sorted(by: { $0.key < $1.key }) {
            guard Self.isValidEnvironmentKey(key) else { throw TmuxError.invalidEnvironmentKey(key) }
            args += ["-e", "\(key)=\(value)"]
        }
        try await execute(args + ["--"] + (await scrubPrefix(keeping: Set(env.keys))) + command)
    }
}
