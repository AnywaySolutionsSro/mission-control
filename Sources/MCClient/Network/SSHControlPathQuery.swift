import Darwin
import Foundation
import MCProtocol
import Synchronization

/// Asks ssh which socket a master uses. `ssh -G` prints the configuration it would connect
/// with, the user's ssh config applied and `%C` expanded (the SHA-1 of the local host, host,
/// port, user and jump host), and exits without connecting.
enum SSHControlPathQuery {
    /// `ssh -G` prints a few KiB; more than this is not ssh's configuration dump.
    static let outputLimit = 64 * 1024
    static let key = "controlpath "

    /// `ssh -G` with the same options a connection of `options` uses, or nil without
    /// multiplexing.
    static func arguments(options: SSHOptions, host: HostAddress) -> [String]? {
        guard options.controlPath != nil else { return nil }
        return ["-G"] + options.arguments(host: host, remoteCommand: nil)
    }

    /// The one `controlpath` line's value, or nil when there is none or more than one.
    static func controlPath(in output: String) -> String? {
        let values = output.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { $0.hasPrefix(key) }
            .map { String($0.dropFirst(key.count)) }
        return values.count == 1 ? values[0] : nil
    }

    /// Runs `ssh -G` and returns the expanded `ControlPath`, or nil when ssh did not finish
    /// within `timeout`, printed too much, or printed no single `controlpath` line.
    static func run(arguments: [String], launcher: any ProcessLauncher, timeout: Duration) async -> String? {
        guard let process = try? launcher.launch(executable: SSHOptions.executable, arguments: arguments) else { return nil }
        _ = Darwin.close(process.writeFD)
        let output = OutputCollector(fd: process.readFD, limit: outputLimit)
        let errors = StderrCollector(fd: process.errorFD)
        let text = await output.text(grace: timeout)
        _ = await errors.summary(grace: .zero)
        process.terminate()
        return text.flatMap(controlPath)
    }
}

/// Drains a descriptor on its own thread, keeping up to `limit` bytes, then closes it.
final class OutputCollector: Sendable {
    private struct State {
        var bytes = Data()
        var overflowed = false
        var finished = false
    }

    private let state = Mutex(State())

    init(fd: Int32, limit: Int) {
        Thread { [self] in
            _ = LinePump.drain(
                read: { buffer in retryingOnInterrupt { read(fd, buffer.baseAddress, buffer.count) } },
                chunk: { chunk in
                    state.withLock {
                        if $0.bytes.count + chunk.count > limit { $0.overflowed = true } else { $0.bytes += chunk }
                    }
                }
            )
            _ = close(fd)
            state.withLock { $0.finished = true }
        }.start()
    }

    /// Waits up to `grace` for end of file. The whole output as UTF-8, or nil when it did
    /// not end in time or went over the limit.
    func text(grace: Duration) async -> String? {
        let deadline = ContinuousClock.now + grace
        while !state.withLock({ $0.finished }), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return state.withLock { $0.finished && !$0.overflowed ? String(decoding: $0.bytes, as: UTF8.self) : nil }
    }
}
