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
    /// without multiplexing; failures (no master running) are ignored. A master's socket
    /// that ssh found nobody listening on is removed (`SSHControlDirectory.removeDeadSocket`);
    /// no other socket in the directory is touched.
    public func exit() async {
        var masters: [String: [String]] = [:]
        for options in [options, options.forControlChannel] {
            if let path = options.controlPath, let arguments = options.control(.exit, host: host) {
                masters[path] = arguments
            }
        }
        guard !masters.isEmpty else { return }
        let (launcher, timeout) = (launcher, timeout)
        let reports = await withTaskGroup(of: (String, String?).self) { group in
            for (path, arguments) in masters {
                group.addTask { (path, await Self.run(arguments: arguments, launcher: launcher, timeout: timeout)) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        for (path, stderr) in reports {
            options.controlDirectory?.removeDeadSocket(reportedBy: stderr, controlPath: path)
        }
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
