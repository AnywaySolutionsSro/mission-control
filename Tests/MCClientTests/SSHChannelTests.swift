import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Launches nothing: hands back pipe ends, and lets the test play the remote side.
final class FakeLauncher: ProcessLauncher {
    struct Launch: Equatable {
        let executable: URL
        let arguments: [String]
    }

    private struct State {
        var launches: [Launch] = []
        var terminations = 0
        var remoteWriteOpen = true
    }

    /// The remote process's stdin (read) and stdout (write).
    let remoteRead: Int32
    let remoteWrite: Int32
    private let localRead: Int32
    private let localWrite: Int32
    private let state = Mutex(State())
    private let fails: Bool

    init(fails: Bool = false) {
        let toRemote = RawIO.pipe()
        let fromRemote = RawIO.pipe()
        (remoteRead, localWrite) = (toRemote.read, toRemote.write)
        (localRead, remoteWrite) = (fromRemote.read, fromRemote.write)
        self.fails = fails
    }

    deinit {
        close(remoteRead)
        closeRemoteWrite()
        if fails {
            close(localRead)
            close(localWrite)
        }
    }

    var launches: [Launch] { state.withLock { $0.launches } }
    var terminations: Int { state.withLock { $0.terminations } }

    func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess {
        state.withLock { $0.launches.append(Launch(executable: executable, arguments: arguments)) }
        if fails { throw FakeError() }
        return LaunchedProcess(readFD: localRead, writeFD: localWrite, terminate: { [self] in
            state.withLock { $0.terminations += 1 }
            closeRemoteWrite()
        })
    }

    private func closeRemoteWrite() {
        let wasOpen = state.withLock { state in
            defer { state.remoteWriteOpen = false }
            return state.remoteWriteOpen
        }
        if wasOpen { close(remoteWrite) }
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

    @Test func defaultLauncherIsFoundationProcess() {
        #expect(SSHChannel.defaultLauncher is FoundationProcessLauncher)
    }
}

@Suite(.timeLimit(.minutes(1))) struct FoundationProcessLauncherTests {
    @Test func connectsToTheChildsStdinAndStdout() throws {
        let process = try FoundationProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: []
        )
        defer {
            close(process.readFD)
            close(process.writeFD)
        }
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
        defer {
            close(process.readFD)
            close(process.writeFD)
        }
        #expect(RawIO.readLine(process.readFD) == nil)
        try await Task.sleep(for: .milliseconds(200))
        process.terminate()
        process.terminate()
    }

    @Test func throwsForAMissingExecutable() {
        #expect(throws: (any Error).self) {
            try FoundationProcessLauncher().launch(
                executable: URL(fileURLWithPath: "/nonexistent/mission-control-test"), arguments: []
            )
        }
    }
}
