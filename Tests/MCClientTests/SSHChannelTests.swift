import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Closes a descriptor at most once.
final class OnceDescriptor: Sendable {
    let fd: Int32
    private let open = Mutex(true)

    init(_ fd: Int32) {
        self.fd = fd
    }

    func close() {
        let wasOpen = open.withLock { isOpen in
            defer { isOpen = false }
            return isOpen
        }
        if wasOpen { _ = Darwin.close(fd) }
    }
}

/// Launches nothing: hands back pipe ends, and lets the test play the remote side.
final class FakeLauncher: ProcessLauncher {
    struct Launch: Equatable {
        let executable: URL
        let arguments: [String]
    }

    private struct State {
        var launches: [Launch] = []
        var terminations = 0
    }

    /// The remote process's stdin (read), stdout (write) and stderr (write).
    let remoteRead: Int32
    private let remoteOut: OnceDescriptor
    private let remoteErr: OnceDescriptor
    private let local: [Int32]
    private let state = Mutex(State())
    private let fails: Bool
    private let holdsStderr: Bool

    var remoteWrite: Int32 { remoteOut.fd }
    var remoteError: Int32 { remoteErr.fd }

    /// `holdsStderr` keeps the remote stderr open after terminate, like a lingering child.
    init(fails: Bool = false, holdsStderr: Bool = false) {
        let toRemote = RawIO.pipe()
        let fromRemote = RawIO.pipe()
        let errors = RawIO.pipe()
        remoteRead = toRemote.read
        remoteOut = OnceDescriptor(fromRemote.write)
        remoteErr = OnceDescriptor(errors.write)
        local = [fromRemote.read, toRemote.write, errors.read]
        self.fails = fails
        self.holdsStderr = holdsStderr
    }

    deinit {
        close(remoteRead)
        remoteOut.close()
        remoteErr.close()
        if fails { local.forEach { close($0) } }
    }

    var launches: [Launch] { state.withLock { $0.launches } }
    var terminations: Int { state.withLock { $0.terminations } }

    func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess {
        let count = state.withLock { state in
            state.launches.append(Launch(executable: executable, arguments: arguments))
            return state.launches.count
        }
        if fails { throw FakeError() }
        // Every launch hands out the same descriptors, and the channel closes them: a second
        // channel would close them again, and by then they may be another test's.
        #expect(count == 1, "one channel per FakeLauncher")
        let (out, err, holds) = (remoteOut, remoteErr, holdsStderr)
        return LaunchedProcess(readFD: local[0], writeFD: local[1], errorFD: local[2], terminate: { [self] in
            state.withLock { $0.terminations += 1 }
            out.close()
            if !holds { err.close() }
        })
    }
}

@Suite(.timeLimit(.minutes(1))) struct SSHChannelTests {
    private let host = HostAddress("studio")!
    private let socketPath = "/Users/me/Library/Application Support/MissionControl/control.sock"

    @Test func launchesSystemSSHWithTheCommandArguments() throws {
        let launcher = FakeLauncher()
        _ = try SSHChannel(host: host, socketPath: socketPath, launcher: launcher)
        #expect(launcher.launches == [FakeLauncher.Launch(
            executable: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: try SSHCommand.arguments(host: host, socketPath: socketPath)
        )])
    }

    @Test func exchangesLinesAndTerminatesOnClose() async throws {
        let launcher = FakeLauncher()
        let channel = try SSHChannel(host: host, socketPath: socketPath, launcher: launcher)

        try await channel.write(Data("{\"hello\":{}}\n".utf8))
        #expect(RawIO.readLine(launcher.remoteRead) == "{\"hello\":{}}")

        let lines = channel.lines()
        RawIO.send(launcher.remoteWrite, "one\ntwo\n")
        var iterator = lines.makeAsyncIterator()
        #expect(try await iterator.next() == Data("one".utf8))
        #expect(try await iterator.next() == Data("two".utf8))

        // Bytes are counted as they arrive, before a line is complete: that is how a long
        // line on a slow link is told from silence.
        #expect(channel.bytesReceived == 8)
        RawIO.send(launcher.remoteWrite, "half a li")
        while channel.bytesReceived < 17 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(channel.bytesReceived == 17)

        await channel.close()
        #expect(try await iterator.next() == nil)
        #expect(launcher.terminations >= 1)
        await #expect(throws: ChannelError.closed) { try await channel.write(Data("x\n".utf8)) }
    }

    @Test func refusesUnsafeSocketPathsBeforeLaunching() {
        let launcher = FakeLauncher()
        #expect(throws: SSHCommandError.unsafeSocketPath) {
            try SSHChannel(host: host, socketPath: "/tmp/it's.sock", launcher: launcher)
        }
        #expect(launcher.launches.isEmpty)
    }

    @Test func propagatesLaunchFailures() {
        let launcher = FakeLauncher(fails: true)
        #expect(throws: FakeError.self) {
            try SSHChannel(host: host, socketPath: socketPath, launcher: launcher)
        }
    }

    @Test func reportsTheTailOfSSHStderrAfterClosing() async throws {
        let launcher = FakeLauncher()
        let channel = try SSHChannel(host: host, socketPath: socketPath, launcher: launcher)
        let message = "ssh: connect to host studio port 22: Connection refused\r\n\u{1B}[31m"
        RawIO.send(launcher.remoteError, message)

        await channel.close()
        #expect(await channel.diagnostics() == TextSanitizer.plain(message, maxLength: 300))
    }

    @Test func noStderrMeansNoDiagnostics() async throws {
        let launcher = FakeLauncher()
        let channel = try SSHChannel(host: host, socketPath: socketPath, launcher: launcher)
        await channel.close()
        #expect(await channel.diagnostics() == nil)
    }

    @Test func diagnosticsWaitOnlyBrieflyForStderrToEnd() async throws {
        let launcher = FakeLauncher(holdsStderr: true)
        let channel = try SSHChannel(
            host: host, socketPath: socketPath, launcher: launcher, diagnosticsGrace: .milliseconds(50)
        )
        RawIO.send(launcher.remoteError, "still talking")
        await channel.close()
        // Give the stderr reader a moment to pick the bytes up.
        try await Task.sleep(for: .milliseconds(20))
        let start = ContinuousClock.now
        // Without end of file the grace period bounds the wait, and the text so far is reported.
        #expect(await channel.diagnostics() == "still talking")
        #expect(ContinuousClock.now - start >= .milliseconds(50))
    }

    @Test func cancelledCallerDoesNotWaitForStderr() async throws {
        let launcher = FakeLauncher(holdsStderr: true)
        let channel = try SSHChannel(
            host: host, socketPath: socketPath, launcher: launcher, diagnosticsGrace: .seconds(30)
        )
        await channel.close()
        let start = ContinuousClock.now
        let task = Task { await channel.diagnostics() }
        task.cancel()
        #expect(await task.value == nil)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func defaultLauncherIsFoundationProcess() {
        #expect(SSHChannel.defaultLauncher is FoundationProcessLauncher)
    }
}

@Suite(.timeLimit(.minutes(1))) struct FoundationProcessLauncherTests {
    @Test func connectsToTheChildsStdinAndStdout() throws {
        let process = try FoundationProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: []
        )
        defer { [process.readFD, process.writeFD, process.errorFD].forEach { close($0) } }
        RawIO.send(process.writeFD, "ping\n")
        #expect(RawIO.readLine(process.readFD) == "ping")

        process.terminate()
        // Only reaches end of file if the parent closed its copy of the child's stdout.
        #expect(RawIO.readLine(process.readFD) == nil)
    }

    @Test func terminatingAnExitedProcessIsHarmless() async throws {
        let process = try FoundationProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: []
        )
        defer { [process.readFD, process.writeFD, process.errorFD].forEach { close($0) } }
        #expect(RawIO.readLine(process.readFD) == nil)
        try await Task.sleep(for: .milliseconds(200))
        process.terminate()
        process.terminate()
    }

    @Test func connectsToTheChildsStderr() throws {
        let process = try FoundationProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/ls"), arguments: ["/nonexistent-mission-control"]
        )
        defer { [process.readFD, process.writeFD, process.errorFD].forEach { close($0) } }
        #expect(RawIO.readLine(process.errorFD)?.contains("No such file") == true)
        #expect(RawIO.readLine(process.errorFD) == nil)
    }

    @Test func throwsForAMissingExecutable() {
        #expect(throws: (any Error).self) {
            try FoundationProcessLauncher().launch(
                executable: URL(fileURLWithPath: "/nonexistent/mission-control-test"), arguments: []
            )
        }
    }
}

@Suite struct StderrTailTests {
    @Test func keepsOnlyTheLastBytes() {
        var tail = StderrTail(capacity: 4)
        tail.append(Data("ab".utf8))
        #expect(tail.bytes == Data("ab".utf8))
        tail.append(Data("cdef".utf8))
        #expect(tail.bytes == Data("cdef".utf8))
        tail.append(Data("g".utf8))
        #expect(tail.bytes == Data("defg".utf8))
    }

    @Test func defaultCapacityIs4KiB() {
        var tail = StderrTail()
        tail.append(Data(repeating: 0x61, count: 5000))
        #expect(tail.bytes.count == 4096)
    }

    @Test func summaryIsSanitizedAndCapped() {
        var tail = StderrTail()
        #expect(tail.summary == nil)
        tail.append(Data("\u{1B}[0m \n".utf8))
        #expect(tail.summary == nil)
        tail.append(Data(String(repeating: "x", count: 1000).utf8))
        #expect(tail.summary?.count == 300)
    }
}
