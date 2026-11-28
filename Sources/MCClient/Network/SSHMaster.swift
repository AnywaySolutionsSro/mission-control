import Darwin
import Dispatch
import Foundation
import MCProtocol

/// The shared ssh master for one host (OpenSSH `ControlMaster`), which every multiplexed
/// ssh rides. After sleep or a network change its TCP connection may be dead while the
/// process still runs, and new channels would hang on it: `exit()` closes it so the next
/// ssh opens a fresh connection (and becomes the new master).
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

    /// Asks the master to close every channel and exit, then removes stale sockets.
    /// Does nothing without multiplexing; failures (no master running) are ignored.
    public func exit() async {
        guard let arguments = options.control(.exit, host: host) else { return }
        await Self.run(arguments: arguments, launcher: launcher, timeout: timeout)
        options.controlDirectory?.removeStaleSockets()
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
    /// `timeout`, after which it is terminated.
    static func run(arguments: [String], launcher: any ProcessLauncher, timeout: Duration) async {
        guard let process = try? launcher.launch(executable: SSHOptions.executable, arguments: arguments) else { return }
        _ = Darwin.close(process.writeFD)
        let output = StderrCollector(fd: process.readFD)
        let errors = StderrCollector(fd: process.errorFD)
        _ = await output.summary(grace: timeout)
        _ = await errors.summary(grace: timeout)
        process.terminate()
    }
}
