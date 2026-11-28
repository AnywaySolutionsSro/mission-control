import Darwin
import Foundation
import MCProtocol

/// A running forward process.
public protocol ForwardProcess: Sendable {
    /// Asks the process to exit (SIGTERM). Safe to call more than once.
    func terminate()
}

/// Starts a forward process from an executable and an argument array (never a shell string)
/// and reports its exit, with the tail of its stderr, exactly once.
public protocol ForwardLaunching: Sendable {
    func launch(
        executable: URL, arguments: [String], onExit: @escaping @Sendable (String?) -> Void
    ) throws -> any ForwardProcess
}

/// Launches with Foundation's `Process`: stdin and stdout on /dev/null, stderr drained into
/// a short sanitized tail.
public struct FoundationForwardLauncher: ForwardLaunching {
    /// How long the exit report waits for stderr to end after the process exits.
    static let stderrGrace: Duration = .seconds(1)

    /// `Process` is documented thread-safe for `terminate()`, the only call made after launch.
    private final class Running: ForwardProcess, @unchecked Sendable {
        let process: Process

        init(_ process: Process) {
            self.process = process
        }

        func terminate() {
            process.terminate()
        }
    }

    public init() {}

    public func launch(
        executable: URL, arguments: [String], onExit: @escaping @Sendable (String?) -> Void
    ) throws -> any ForwardProcess {
        var fds: [Int32] = [-1, -1]
        try check(pipe(&fds))
        let (readEnd, writeEnd) = (fds[0], fds[1])
        // The child's end is closed here either way, so the collector sees end of file once
        // the child is gone (or at once when it never started). The collector closes readEnd.
        defer { _ = close(writeEnd) }
        let stderr = StderrCollector(fd: readEnd)
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle(fileDescriptor: writeEnd, closeOnDealloc: false)
        // Set before `run()`, so an exit right after launch is still reported.
        process.terminationHandler = { _ in
            Task { onExit(await stderr.summary(grace: Self.stderrGrace)) }
        }
        do {
            try process.run()
        } catch {
            throw PortForwardError.launchFailed(TextSanitizer.plain(error.localizedDescription, maxLength: 160))
        }
        return Running(process)
    }
}
