import Darwin
import Foundation
import MCProtocol

/// A running child process wired to the caller through three pipes.
public struct LaunchedProcess: Sendable {
    /// The parent's end of the child's stdout. Owned by the caller.
    public let readFD: Int32
    /// The parent's end of the child's stdin. Owned by the caller.
    public let writeFD: Int32
    /// The parent's end of the child's stderr. Owned by the caller.
    public let errorFD: Int32
    /// Asks the child to exit. Safe to call more than once.
    public let terminate: @Sendable () -> Void

    public init(readFD: Int32, writeFD: Int32, errorFD: Int32, terminate: @escaping @Sendable () -> Void) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.errorFD = errorFD
        self.terminate = terminate
    }
}

/// Starts a child process from an executable and an argument array (never a shell string).
public protocol ProcessLauncher: Sendable {
    func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess
}

/// Launches with Foundation's `Process`, with stdin, stdout and stderr on pipes.
public struct FoundationProcessLauncher: ProcessLauncher {
    /// `Process` is documented thread-safe for `terminate()`, the only call made after launch.
    private final class ProcessBox: @unchecked Sendable {
        let process: Process

        init(_ process: Process) {
            self.process = process
        }
    }

    public init() {}

    public func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess {
        // Every descriptor listed here is closed on return: all of them on failure, and
        // only the child's ends on success, so the parent sees end of file when it exits.
        var toClose: [Int32] = []
        defer { toClose.forEach { _ = close($0) } }
        let stdin = try makePipe()
        toClose += [stdin.read, stdin.write]
        let stdout = try makePipe()
        toClose += [stdout.read, stdout.write]
        let stderr = try makePipe()
        toClose += [stderr.read, stderr.write]
        for parentEnd in [stdin.write, stdout.read, stderr.read] {
            try check(fcntl(parentEnd, F_SETFD, FD_CLOEXEC))
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle(fileDescriptor: stdin.read, closeOnDealloc: false)
        process.standardOutput = FileHandle(fileDescriptor: stdout.write, closeOnDealloc: false)
        process.standardError = FileHandle(fileDescriptor: stderr.write, closeOnDealloc: false)
        try process.run()

        toClose = [stdin.read, stdout.write, stderr.write]
        let box = ProcessBox(process)
        return LaunchedProcess(
            readFD: stdout.read,
            writeFD: stdin.write,
            errorFD: stderr.read,
            terminate: { box.process.terminate() }
        )
    }

    private func makePipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        try check(pipe(&fds))
        return (fds[0], fds[1])
    }
}

/// Reaches the host's control socket through `/usr/bin/ssh <host> nc -U <socket>`.
public final class SSHChannel: ByteChannel {
    public static let defaultLauncher: any ProcessLauncher = FoundationProcessLauncher()

    private let core: DescriptorChannel
    private let stderr: StderrCollector
    private let diagnosticsGrace: Duration

    /// Validates the arguments (see `SSHCommand`) before launching anything.
    /// `diagnosticsGrace` bounds how long `diagnostics()` waits for ssh's stderr to end.
    public init(
        host: HostAddress,
        socketPath: String,
        launcher: any ProcessLauncher,
        options: SSHOptions = .standalone,
        identity: SSHIdentity? = nil,
        diagnosticsGrace: Duration = .seconds(1)
    ) throws {
        // `identity` is a shorthand for options that carry it.
        let arguments = try SSHCommand.arguments(
            host: host, socketPath: socketPath, options: identity.map(options.with) ?? options)
        let process = try launcher.launch(executable: SSHCommand.executable, arguments: arguments)
        stderr = StderrCollector(fd: process.errorFD)
        self.diagnosticsGrace = diagnosticsGrace
        core = DescriptorChannel(
            readFD: process.readFD,
            writeFD: process.writeFD,
            interrupt: process.terminate,
            release: {
                _ = Darwin.close(process.readFD)
                _ = Darwin.close(process.writeFD)
            }
        )
    }

    public func lines() -> AsyncThrowingStream<Data, any Error> {
        core.lines()
    }

    public var bytesReceived: Int64 { core.bytesReceived }

    public func write(_ data: Data) async throws {
        try await core.write(data)
    }

    public func close() async {
        core.close()
    }

    /// The sanitized tail (≤ 300 characters) of ssh's stderr, or nil if it wrote nothing.
    /// Call after `close()`; waits up to `diagnosticsGrace` for ssh to finish writing.
    public func diagnostics() async -> String? {
        await stderr.summary(grace: diagnosticsGrace)
    }
}
