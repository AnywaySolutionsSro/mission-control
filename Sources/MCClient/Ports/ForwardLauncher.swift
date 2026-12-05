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

/// Starts one process per forwarded connection (P2), whose stdin and stdout are that
/// connection's socket, so ssh itself carries the bytes both ways.
public protocol ConnectionLaunching: Sendable {
    /// `stdio` stays the caller's to close; the process gets its own copy of it.
    func launch(
        executable: URL, arguments: [String], stdio: Int32, onExit: @escaping @Sendable (String?) -> Void
    ) throws -> any ForwardProcess
}

/// Launches with Foundation's `Process`: stdin and stdout on /dev/null (or a connection's
/// socket), stderr drained into a short sanitized tail.
public struct FoundationForwardLauncher: ForwardLaunching, ConnectionLaunching {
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
        try start(executable, arguments, input: .nullDevice, output: .nullDevice, onExit: onExit)
    }

    public func launch(
        executable: URL, arguments: [String], stdio: Int32, onExit: @escaping @Sendable (String?) -> Void
    ) throws -> any ForwardProcess {
        let connection = FileHandle(fileDescriptor: stdio, closeOnDealloc: false)
        return try start(executable, arguments, input: connection, output: connection, onExit: onExit)
    }

    private func start(
        _ executable: URL, _ arguments: [String], input: FileHandle, output: FileHandle,
        onExit: @escaping @Sendable (String?) -> Void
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
        process.standardInput = input
        process.standardOutput = output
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
