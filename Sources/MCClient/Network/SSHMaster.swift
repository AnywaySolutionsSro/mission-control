import Darwin
import Dispatch
import Foundation
import MCProtocol

/// The ssh masters for one host and key (OpenSSH `ControlMaster`), which every multiplexed
/// ssh rides: the control channel's and the shared one (`SSHOptions.Channel`). After sleep
/// or a network change a master's TCP connection may be dead while the process still runs,
/// and new channels would hang on it: `exit()` closes both so the next ssh opens a fresh
/// connection (and becomes the new master).
public struct SSHMaster: Sendable {
    /// How long `exit()` waits for `ssh -O exit` before giving up on it.
    public static let defaultTimeout: Duration = .seconds(3)

    public let host: HostAddress
    public let options: SSHOptions
    private let launcher: any ProcessLauncher
    private let timeout: Duration

    public init(host: HostAddress, options: SSHOptions, launcher: any ProcessLauncher, timeout: Duration = defaultTimeout) {
        self.host = host
        self.options = options
        self.launcher = launcher
        self.timeout = timeout
    }

    /// The master of connections made with `identity` (each key has its own).
    public func with(identity: SSHIdentity?) -> SSHMaster {
        SSHMaster(host: host, options: options.with(identity: identity), launcher: launcher, timeout: timeout)
    }

    /// Asks both masters to close every channel and exit, at the same time. Does nothing
    /// without multiplexing; failures (no master running) are ignored. Alongside, `ssh -G`
    /// names each master's socket; a socket that ssh found nobody listening on, at exactly
    /// that path, is removed (`SSHControlDirectory.removeDeadSocket`). No other socket in the
    /// directory is touched.
    public func exit() async {
        var masters: [String: SSHOptions] = [:]
        for options in [options, options.forControlChannel] {
            if let path = options.controlPath {
                masters[path] = options
            }
        }
        guard !masters.isEmpty else { return }
        let (host, launcher, timeout) = (host, launcher, timeout)
        let reports = await withTaskGroup(of: Report.self) { group in
            for (path, options) in masters {
                group.addTask { await Self.report(path: path, options: options, host: host, launcher: launcher, timeout: timeout) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        for report in reports {
            options.controlDirectory?.removeDeadSocket(
                reportedBy: report.stderr, expandedPath: report.expandedPath, controlPath: report.controlPath)
        }
    }

    /// What one master's `ssh -O exit` said, and where `ssh -G` says its socket is.
    struct Report: Sendable {
        let controlPath: String
        let stderr: String?
        let expandedPath: String?
    }

    /// Runs `ssh -O exit` and `ssh -G` for one master at the same time.
    static func report(
        path: String, options: SSHOptions, host: HostAddress, launcher: any ProcessLauncher, timeout: Duration
    ) async -> Report {
        // Both are non-nil: `options` has a ControlPath.
        let exit = options.control(.exit, host: host) ?? []
        let query = SSHControlPathQuery.arguments(options: options, host: host) ?? []
        async let stderr = run(arguments: exit, launcher: launcher, timeout: timeout)
        async let expanded = SSHControlPathQuery.run(arguments: query, launcher: launcher, timeout: timeout)
        return Report(controlPath: path, stderr: await stderr, expandedPath: await expanded)
    }

    /// `exit()` for quitting, where nothing asynchronous runs afterwards: blocks the
    /// caller for at most `timeout` (plus a little) while it runs on another thread.
    public func exitBlocking() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await exit()
            done.signal()
        }
        _ = done.wait(timeout: .now() + .milliseconds(Int(timeout / .milliseconds(1)) + 250))
    }

    /// Runs ssh to completion: its output is drained (and discarded) until end of file or
    /// `timeout`, after which it is terminated. Returns the summary of its stderr.
    static func run(arguments: [String], launcher: any ProcessLauncher, timeout: Duration) async -> String? {
        guard let process = try? launcher.launch(executable: SSHOptions.executable, arguments: arguments) else { return nil }
        _ = Darwin.close(process.writeFD)
        let output = StderrCollector(fd: process.readFD)
        let errors = StderrCollector(fd: process.errorFD)
        _ = await output.summary(grace: timeout)
        let summary = await errors.summary(grace: timeout)
        process.terminate()
        return summary
    }
}
