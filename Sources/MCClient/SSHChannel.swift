import Darwin
import Foundation
import MCProtocol

/// A running child process wired to the caller through two pipes.
public struct LaunchedProcess: Sendable {
    /// The parent's end of the child's stdout. Owned by the caller.
    public let readFD: Int32
    /// The parent's end of the child's stdin. Owned by the caller.
    public let writeFD: Int32
    /// Asks the child to exit. Safe to call more than once.
    public let terminate: @Sendable () -> Void

    public init(readFD: Int32, writeFD: Int32, terminate: @escaping @Sendable () -> Void) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.terminate = terminate
    }
}

/// Starts a child process from an executable and an argument array (never a shell string).
public protocol ProcessLauncher: Sendable {
    func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess
}

/// Launches with Foundation's `Process`. The child's stderr goes to /dev/null.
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
        try check(fcntl(stdin.write, F_SETFD, FD_CLOEXEC))
        try check(fcntl(stdout.read, F_SETFD, FD_CLOEXEC))

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle(fileDescriptor: stdin.read, closeOnDealloc: false)
        process.standardOutput = FileHandle(fileDescriptor: stdout.write, closeOnDealloc: false)
        process.standardError = FileHandle.nullDevice
        try process.run()

        toClose = [stdin.read, stdout.write]
        let box = ProcessBox(process)
        return LaunchedProcess(readFD: stdout.read, writeFD: stdin.write, terminate: { box.process.terminate() })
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

    /// Validates the arguments (see `SSHCommand`) before launching anything.
    public init(host: HostAddress, socketPath: String, launcher: any ProcessLauncher) throws {
        let arguments = try SSHCommand.arguments(host: host, socketPath: socketPath)
        let process = try launcher.launch(executable: SSHCommand.executable, arguments: arguments)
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

    public func write(_ data: Data) async throws {
        try core.write(data)
    }

    public func close() async {
        core.close()
    }
}
