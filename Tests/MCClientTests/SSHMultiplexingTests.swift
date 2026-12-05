import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// A fresh directory under the temporary directory, removed by `cleanUp()`. Short, so
/// control paths in it fit a socket address.
struct ScratchDirectory {
    let path: String

    init() {
        path = "/private/tmp/mc-t-" + String(UUID().uuidString.prefix(8))
        mkdir(path, 0o755)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(atPath: path)
    }

    func mode(_ sub: String) -> mode_t {
        var info = stat()
        lstat(path + "/" + sub, &info)
        return info.st_mode & 0o777
    }
}

@Suite struct SSHOptionsTests {
    private let host = HostAddress("me@studio.local")!

    @Test func standaloneOptionsAreTheClassicOnes() {
        #expect(SSHOptions.standalone.common == [
            "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
            "-o", "ConnectTimeout=10",
        ])
        // Only the control channel's ssh gives up on a dead connection in under 10 s;
        // terminals and forwards keep the patient values.
        #expect(SSHOptions.standalone.forControlChannel.common.prefix(6) == [
            "-o", "BatchMode=yes", "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=3",
        ])
        #expect(SSHOptions.controlAliveInterval * SSHOptions.controlAliveCountMax < 10)
        #expect(SSHOptions.standalone.control(.exit, host: host) == nil)
        #expect(SSHOptions.executable.path == "/usr/bin/ssh")
    }

    @Test func multiplexingSharesOneMasterThroughThePrivateDirectory() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let options = SSHOptions(controlDirectory: directory)
        #expect(options.common.suffix(6) == [
            "-o", "ControlMaster=auto", "-o", "ControlPath=" + scratch.path + "/cm/%C", "-o", "ControlPersist=60",
        ])
        #expect(options.arguments(host: host, remoteCommand: "nc -U '/s'") == ["-T"] + options.common + ["--", "me@studio.local", "nc -U '/s'"])
        #expect(options.arguments(host: host, remoteCommand: nil, tty: true, extra: ["-N", "-L", "3000:localhost:3000"])
            == ["-t"] + options.common + ["-N", "-L", "3000:localhost:3000", "--", "me@studio.local"])
        #expect(options.control(.exit, host: host) == ["-O", "exit", "-o", "ControlPath=" + scratch.path + "/cm/%C", "--", "me@studio.local"])
        #expect(options.control(.check, host: host)?.prefix(2) == ["-O", "check"])
        #expect(try SSHCommand.arguments(host: host, socketPath: "/s.sock", options: options).contains("ControlMaster=auto"))
    }

    /// Audit finding 5: ssh compresses per connection, so the control channel has a master
    /// of its own and is the only one compressed.
    @Test func onlyTheControlChannelIsCompressedOnAMasterOfItsOwn() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let shared = SSHOptions(controlDirectory: directory)
        let control = shared.forControlChannel
        #expect(shared.channel == .shared)
        #expect(control.channel == .control)
        #expect(control.forControlChannel == control)
        #expect(control.common.contains("Compression=yes"))
        #expect(control.controlPath == scratch.path + "/cm/c-%C")
        #expect(!shared.common.contains { $0.hasPrefix("Compression") })

        let channel = try SSHCommand.arguments(host: host, socketPath: "/s.sock", options: shared)
        #expect(channel.contains("Compression=yes"))
        #expect(channel.contains("ControlPath=" + scratch.path + "/cm/c-%C"))
        #expect(try SSHCommand.arguments(host: host, socketPath: "/s.sock").contains("Compression=yes"))
        // A terminal and a port forward are left as they are.
        let terminal = shared.arguments(host: host, remoteCommand: "tmux attach", tty: true)
        let forward = try PortForwardCommand.arguments(
            host: host, localPort: 3000, remotePort: 3000, remoteAddress: .loopbackV4, options: shared)
        for argv in [terminal, forward] {
            #expect(!argv.contains { $0.hasPrefix("Compression") })
            #expect(!argv.contains { $0.contains("/c-%C") })
        }
        // Nothing here ever asks for more than the restricted key allows.
        for argv in [channel, terminal, forward] {
            #expect(!argv.contains("-A") && !argv.contains("-R") && !argv.contains("ForwardAgent=yes"))
            #expect(!argv.contains { $0.hasPrefix("PermitLocalCommand") || $0.hasPrefix("ProxyCommand") })
        }
    }

    @Test func theFourMastersNeverShareASocketAndEveryNameFits() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let paths = [(false, false), (false, true), (true, false), (true, true)].map {
            directory.controlPath(appKey: $0.0, controlChannel: $0.1)
        }
        #expect(paths == ["%C", "c-%C", "k-%C", "k-c-%C"].map { scratch.path + "/cm/" + $0 })
        #expect(directory.controlPath == paths[0])
        #expect(directory.appKeyControlPath == paths[2])
        // "/k-c-" + 40 hex characters + ssh's 17-character suffix while binding.
        #expect(SSHControlDirectory.expandedNameLength == 5 + 40 + 17)
        let longest = String(repeating: "a", count: SSHControlDirectory.socketPathLimit - SSHControlDirectory.expandedNameLength - 1)
        #expect(SSHControlDirectory.isUsable("/" + longest))
        #expect(!SSHControlDirectory.isUsable("/" + longest + "a"))
    }
}

/// The app's own key (G5) composed with the shared master (G3).
@Suite struct SSHIdentityOptionsTests {
    private let host = HostAddress("me@studio.local")!

    @Test func theAppKeyHasItsOwnMasterAndItsOptionsComeFirst() async throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let personal = SSHOptions(controlDirectory: directory)
        let app = personal.with(identity: identity)
        #expect(app.identity == identity)
        #expect(app.controlDirectory == directory)
        #expect(app.with(identity: nil) == personal)

        // Never one master for both keys: riding the other's connection would skip mc-relay.
        #expect(personal.controlPath == scratch.path + "/cm/%C")
        #expect(app.controlPath == scratch.path + "/cm/k-%C")
        #expect(app.forControlChannel.controlPath == scratch.path + "/cm/k-c-%C")
        #expect(app.forControlChannel.identity == identity)
        #expect(app.forControlChannel.with(identity: nil) == personal.forControlChannel)
        #expect(directory.appKeyControlPath == scratch.path + "/cm/k-%C")
        #expect(app.common.contains("ControlPath=" + scratch.path + "/cm/k-%C"))
        #expect(app.control(.exit, host: host)
            == ["-O", "exit"] + identity.options + ["-o", "ControlPath=" + scratch.path + "/cm/k-%C", "--", "me@studio.local"])
        // R1 G3-1: every argv built here for the app's key carries its identity and pinning
        // options, before anything else could set them: the channel, a terminal, a control command.
        let pinned = [
            "-i", "/k/id", "IdentitiesOnly=yes", "IdentityAgent=none", "UserKnownHostsFile=\"/k/known_hosts\"",
            "GlobalKnownHostsFile=/dev/null", "StrictHostKeyChecking=yes", "UpdateHostKeys=no",
        ]
        let argvs = [
            app.arguments(host: host, remoteCommand: "x"), app.arguments(host: host, remoteCommand: "x", tty: true),
            app.arguments(host: host, remoteCommand: nil, extra: ["-N"]),
            try #require(app.control(.exit, host: host)), try #require(app.control(.check, host: host)),
            try SSHCommand.arguments(host: host, socketPath: "/s/control.sock", options: app),
        ]
        for argv in argvs {
            let beforeHost = Array(argv.prefix { $0 != "--" })
            for option in pinned { #expect(beforeHost.contains(option), "\(option) in \(argv)") }
            // ssh keeps the first value of an option: nothing may come before the identity's.
            let firstOption = try #require(beforeHost.firstIndex(of: "-o"))
            #expect(beforeHost[firstOption + 1] == "IdentitiesOnly=yes")
        }
        // The user's own setup carries none of them.
        #expect(!personal.arguments(host: host, remoteCommand: "x").contains("-i"))
        #expect(SSHOptions.standalone.with(identity: identity).controlPath == nil)
        #expect(SSHOptions.standalone.with(identity: identity).control(.exit, host: host) == nil)

        // ssh keeps the first value of an option, so the identity leads.
        #expect(app.arguments(host: host, remoteCommand: "x", tty: true)
            == identity.options + ["-t"] + app.common + ["--", "me@studio.local", "x"])

        let launcher = FakeLauncher()
        let channel = try SSHChannel(host: host, socketPath: "/s/control.sock", launcher: launcher, options: app)
        let launched = try #require(launcher.launches.first?.arguments)
        #expect(launched.prefix(2) == ["-i", "/k/id"])
        #expect(launched.contains("ControlPath=" + scratch.path + "/cm/k-c-%C"))
        await channel.close()
        // The `identity:` shorthand is the same thing. A launcher of its own: each channel
        // closes the descriptors its launch handed out.
        let other = FakeLauncher()
        let short = try SSHChannel(host: host, socketPath: "/s/control.sock", launcher: other, options: personal, identity: identity)
        #expect(other.launches.first?.arguments == launched)
        await short.close()

        #expect(SSHMaster(host: host, options: personal, launcher: launcher).with(identity: identity).options == app)
    }
}

@Suite struct SSHControlDirectoryTests {
    @Test func createsAMissingDirectoryPrivate() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        #expect(directory.path == scratch.path + "/cm")
        #expect(directory.controlPath == scratch.path + "/cm/%C")
        #expect(scratch.mode("cm") == 0o700)
        // Preparing again accepts it as it is.
        #expect(try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"]) == directory)
    }

    @Test func tightensItsOwnDirectoryOrRefusesIt() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let path = scratch.path + "/open"
        mkdir(path, 0o755)
        chmod(path, 0o755)
        #expect(throws: SSHControlDirectoryError.unsafe(path)) {
            try SSHControlDirectory.prepare(candidates: [path], changeMode: { _, _ in -1 })
        }
        _ = try SSHControlDirectory.prepare(candidates: [path])
        #expect(scratch.mode("open") == 0o700)
    }

    @Test func refusesALinkAFileOrAnotherUsersDirectory() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let target = scratch.path + "/target"
        mkdir(target, 0o700)
        let link = scratch.path + "/link"
        symlink(target, link)
        let file = scratch.path + "/file"
        FileManager.default.createFile(atPath: file, contents: Data())
        for path in [link, file] {
            #expect(throws: SSHControlDirectoryError.unsafe(path)) { try SSHControlDirectory.prepare(candidates: [path]) }
        }
        #expect(throws: SSHControlDirectoryError.unsafe(target)) {
            try SSHControlDirectory.prepare(candidates: [target], owner: getuid() + 1)
        }
        // The shared /tmp itself belongs to root.
        #expect(throws: SSHControlDirectoryError.unsafe("/private/tmp")) {
            try SSHControlDirectory.prepare(candidates: ["/private/tmp"])
        }
    }

    @Test func reportsWhatCannotBeCreated() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let missingParent = scratch.path + "/no/cm"
        #expect(throws: SSHControlDirectoryError.system(missingParent, ENOENT)) {
            try SSHControlDirectory.prepare(candidates: [missingParent])
        }
        let file = scratch.path + "/file"
        FileManager.default.createFile(atPath: file, contents: Data())
        #expect(throws: SSHControlDirectoryError.system(file + "/cm", ENOTDIR)) {
            try SSHControlDirectory.prepare(candidates: [file + "/cm"])
        }
    }

    @Test func skipsPathsSSHCannotUse() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let long = "/private/tmp/" + String(repeating: "a", count: 40)
        for bad in ["relative/cm", scratch.path + "/cm/", scratch.path + "/../cm", "/tmp/with space", "/tmp/%h", long] {
            #expect(!SSHControlDirectory.isUsable(bad), "\(bad)")
        }
        #expect(throws: SSHControlDirectoryError.noUsablePath) { try SSHControlDirectory.prepare(candidates: ["x", long]) }
        let directory = try SSHControlDirectory.prepare(candidates: [long, scratch.path + "/cm"])
        #expect(directory.path == scratch.path + "/cm")
    }

    @Test func theStandardCandidatesPreferTheUsersCaches() {
        #expect(SSHControlDirectory.standardCandidates(home: "/Users/me", uid: 501) == [
            "/Users/me/Library/Caches/mc-ssh", "/private/tmp/mc-ssh-501",
        ])
        #expect(SSHControlDirectory.standardCandidates().count == 2)
    }
}

/// A launcher for `ssh -O …` runs: every launch gets pipes of its own (closing both masters
/// launches two at once), and the pretend ssh lingers until it is terminated.
final class MasterLauncher: ProcessLauncher, Sendable {
    private struct State {
        var launches: [[String]] = []
        var terminations = 0
    }

    private let state = Mutex(State())
    private let fails: Bool
    /// What the pretend ssh writes to stderr for each argv.
    private let stderr: @Sendable ([String]) -> String
    /// What the pretend `ssh -G` prints; nil keeps its stdout open until it is terminated.
    private let configuration: @Sendable ([String]) -> String?

    init(
        fails: Bool = false,
        stderr: @escaping @Sendable ([String]) -> String = { _ in "" },
        configuration: @escaping @Sendable ([String]) -> String? = { _ in nil }
    ) {
        self.fails = fails
        self.stderr = stderr
        self.configuration = configuration
    }

    struct Launch: Equatable {
        let arguments: [String]
    }

    var launches: [Launch] { state.withLock { $0.launches.map(Launch.init) } }
    /// The `ssh -O …` launches, without the `ssh -G` queries beside them.
    var controlLaunches: [Launch] { launches.filter { $0.arguments.first == "-O" } }
    var terminations: Int { state.withLock { $0.terminations } }

    func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess {
        state.withLock { $0.launches.append(arguments) }
        if fails { throw FakeError() }
        var (input, output, errors): ([Int32], [Int32], [Int32]) = ([-1, -1], [-1, -1], [-1, -1])
        guard pipe(&input) == 0, pipe(&output) == 0, pipe(&errors) == 0 else {
            (input + output + errors).filter { $0 >= 0 }.forEach { _ = close($0) }
            throw FakeError()
        }
        let message = Array(stderr(arguments).utf8)
        _ = message.withUnsafeBytes { write(errors[1], $0.baseAddress, $0.count) }
        var lingering = [input[0], output[1], errors[1]]
        if arguments.first == "-G", let printed = configuration(arguments) {
            _ = Array(printed.utf8).withUnsafeBytes { write(output[1], $0.baseAddress, $0.count) }
            _ = close(output[1])
            lingering = [input[0], errors[1]]
        }
        // The far ends close once, when the process is terminated.
        let farEnds = Mutex<[Int32]>(lingering)
        return LaunchedProcess(readFD: output[0], writeFD: input[1], errorFD: errors[0], terminate: { [self] in
            state.withLock { $0.terminations += 1 }
            farEnds.withLock { ends in
                ends.forEach { _ = close($0) }
                ends = []
            }
        })
    }
}

@Suite(.timeLimit(.minutes(1))) struct SSHMasterTests {
    private let host = HostAddress("studio")!

    @Test func withoutMultiplexingThereIsNoMasterToClose() async {
        let launcher = MasterLauncher()
        await SSHMaster(host: host, options: .standalone, launcher: launcher).exit()
        #expect(launcher.launches.isEmpty)
    }

    @Test func exitAsksTheMasterToQuitAndEndsALingeringSSH() async throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"]))
        let launcher = MasterLauncher()
        let master = SSHMaster(host: host, options: options, launcher: launcher, timeout: .milliseconds(50))
        #expect(master.host == host)
        #expect(master.options == options)
        await master.exit()
        // Both of the key's masters: the control channel's and the shared one, each with an
        // `ssh -G` beside it that names its socket.
        #expect(Set(launcher.controlLaunches.map(\.arguments)) == [
            options.control(.exit, host: host)!, options.forControlChannel.control(.exit, host: host)!,
        ])
        #expect(Set(launcher.launches.filter { $0.arguments.first == "-G" }.map(\.arguments)) == [
            ["-G"] + options.arguments(host: host, remoteCommand: nil),
            ["-G"] + options.forControlChannel.arguments(host: host, remoteCommand: nil),
        ])
        #expect(launcher.launches.count == 4)
        #expect(launcher.terminations == 4)
        // Asked from the control channel's own options, both commands are the same one: the
        // control master is asked once.
        let again = MasterLauncher()
        await SSHMaster(host: host, options: options.forControlChannel, launcher: again, timeout: .milliseconds(50)).exit()
        #expect(again.controlLaunches.map(\.arguments) == [options.forControlChannel.control(.exit, host: host)!])
        #expect(again.launches.count == 2)
    }

    @Test func aLaunchFailureIsIgnored() async throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"]))
        let launcher = MasterLauncher(fails: true)
        await SSHMaster(host: host, options: options, launcher: launcher).exit()
        #expect(launcher.launches.count == 4)
    }

    @Test func exitBlockingWaitsAtMostTheTimeout() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"]))
        let launcher = MasterLauncher()
        let start = ContinuousClock.now
        SSHMaster(host: host, options: options, launcher: launcher, timeout: .milliseconds(50)).exitBlocking()
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(launcher.controlLaunches.count == 2)
        #expect(SSHMaster.defaultTimeout == .seconds(3))
    }
}
